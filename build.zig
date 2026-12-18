const std = @import("std");
const builtin = @import("builtin");
const math = @import("math");
const build_zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    var target_query = b.standardTargetOptionsQueryOnly(.{});
    // On a macOS host the default target names the host's macOS version. That
    // makes it non-native, so zig compiles sx, the shims and its libc++
    // against the macOS libc zig bundles instead of the host SDK. Zig 0.16.0
    // cannot compile its libc++ against the macOS 27.2 SDK: in C++20 that
    // math.h leaves INFINITY to a `__need_infinity_nan` the bundled float.h
    // does not know.
    if (builtin.os.tag == .macos and target_query.os_tag == null) {
        const host_os = b.graph.host.result.os;
        target_query.os_tag = .macos;
        target_query.os_version_min = .{ .semver = host_os.version_range.semver.min };
        target_query.os_version_max = .{ .semver = host_os.version_range.semver.max };
    }
    const target = b.resolveTargetQuery(target_query);
    // Default to ReleaseSafe; pass -Doptimize=Debug for Debug (`b.release_mode`
    // is `.off` both when `--release` is omitted and for `--release=off`).
    const optimize: std.builtin.OptimizeMode = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Prioritize performance, safety, or binary size",
    ) orelse switch (b.release_mode) {
        .off, .any, .safe => .ReleaseSafe,
        .fast => .ReleaseFast,
        .small => .ReleaseSmall,
    };
    const sx_version = b.option([]const u8, "version", "Compiler version string") orelse build_zon.version;
    const verify_lookup_memo = b.option(bool, "verify-lookup-memo", "Re-walk lookups on LookupMemo hits to assert agreement") orelse false;
    const build_opts = b.addOptions();
    build_opts.addOption([]const u8, "version", sx_version);
    build_opts.addOption(bool, "verify_lookup_memo", verify_lookup_memo);
    const build_opts_mod = build_opts.createModule();

    const static_llvm = b.option(bool, "static-llvm", "Statically link LLVM (self-contained binary, no LLVM needed at runtime)") orelse false;
    const llvm_prefix = b.option([]const u8, "llvm-prefix", "Path to the LLVM 22 installation (default: found from the host OS and CPU)") orelse defaultLlvmPrefix(b.graph.io);

    const include_dir = b.fmt("{s}/include", .{llvm_prefix});
    const lib_dir = b.fmt("{s}/lib", .{llvm_prefix});
    const llvm_config = b.fmt("{s}/bin/llvm-config", .{llvm_prefix});

    // The lexical layer alone — no C sources, no LLVM. Tools that only need to
    // tokenize import this instead of the whole compiler.
    const lexmod = b.addModule("sxlex", .{
        .root_source_file = b.path("src/lex_root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const mod = b.addModule("sx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("sxlex", lexmod);

    mod.addSystemIncludePath(.{ .cwd_relative = include_dir });
    mod.addSystemIncludePath(.{ .cwd_relative = "." }); // for clang_shim.h
    mod.addLibraryPath(.{ .cwd_relative = lib_dir });
    mod.link_libc = true;
    mod.addCSourceFile(.{
        .file = b.path("llvm_shim.c"),
        .flags = &.{b.fmt("-I{s}", .{include_dir})},
    });
    // The `_Thread_local`-backed JNIEnv* slot.
    // Linked into sx-the-compiler so the JIT process-symbol generator
    // can resolve `sx_jni_env_tl_get` / `sx_jni_env_tl_set` without the
    // user importing the runtime module. AOT outputs pick up the same
    // .c file via lower-side auto-injected c_import.
    mod.addCSourceFile(.{
        .file = b.path("library/vendors/sx_jni_runtime/sx_jni_env_tl.c"),
        .flags = &.{},
    });
    // Error return-trace runtime — `_Thread_local` ring buffer.
    // Same linkage rationale as the JNIEnv* slot above: linked into the
    // compiler so the JIT resolves `sx_trace_*` via dlsym; AOT outputs pick it
    // up via a lower-side auto-injected c_import (gated on needs_trace_runtime).
    mod.addCSourceFile(.{
        .file = b.path("library/vendors/sx_trace_runtime/sx_trace.c"),
        .flags = &.{},
    });
    // The worker slot of the fiber scheduler, linked for the same reason.
    mod.addCSourceFile(.{
        .file = b.path("library/vendors/sx_fiber_runtime/sx_fiber.c"),
        .flags = &.{},
    });
    const target_os = target.result.os.tag;

    var cpp_flags: std.ArrayList([]const u8) = .empty;
    cpp_flags.appendSlice(b.allocator, &.{
        b.fmt("-I{s}", .{include_dir}),
        "-std=c++17",
        "-fno-rtti",
        "-fno-exceptions",
        // Zig turns UBSan on for C/C++ by default, emitting `__ubsan_handle_*`
        // calls into a runtime nothing links here — every non-Debug build then
        // fails to link this object. Debug hides it (it links the runtime).
        // Trap instead: the checks stay, the runtime dependency goes.
        "-fsanitize-trap=undefined",
        "-D__STDC_CONSTANT_MACROS",
        "-D__STDC_FORMAT_MACROS",
        "-D__STDC_LIMIT_MACROS",
        b.fmt("-DSX_LLVM_PREFIX=\"{s}\"", .{llvm_prefix}),
    }) catch @panic("OOM");
    if (optimize != .Debug) {
        cpp_flags.append(b.allocator, "-O2") catch @panic("OOM");
    }
    // On Linux, apt's LLVM/clang is built against libstdc++ (GCC). Zig's clang
    // defaults to libc++, which isn't present here — so clang_shim.cpp can't
    // even find `<optional>`. Point it at the SYSTEM libstdc++ headers so it
    // compiles against the same C++ stdlib `libclang-cpp` uses (the std:: ABI
    // must match across the call boundary; zig's bundled libc++ would mismatch).
    // Discover the headers from g++'s version (e.g. 13 → /usr/include/c++/13 +
    // the arch-specific bits/ dir). A host that is not Linux has no libstdc++
    // of a Linux target: there the shim compiles against zig's libc++, and no
    // g++ runs.
    const system_libstdcxx = builtin.os.tag == .linux and target_os == .linux;
    if (system_libstdcxx) {
        const gxxver = std.mem.trim(u8, b.run(&.{ "g++", "-dumpversion" }), " \t\r\n");
        const host_arch = @tagName(target.result.cpu.arch);
        cpp_flags.appendSlice(b.allocator, &.{
            // Compile against the SYSTEM libstdc++ headers (not zig's bundled
            // libc++), matching the ABI of apt's libstdc++-built libclang-cpp.
            // `-nostdinc++` drops zig's libc++ from the C++ search. The libstdc++
            // dirs go in via `-I` (not `-isystem`) ON PURPOSE: zig auto-adds
            // `/usr/include` ahead of any `-isystem` we pass, which would leave
            // the C++ dirs sorted AFTER it — and libstdc++'s `<cstdlib>` does
            // `#include_next <stdlib.h>`, which only searches dirs LATER than the
            // including C++ header. `-I` places the C++ dirs before `/usr/include`
            // so that `#include_next` resolves the C headers there: the object
            // carries the libstdc++ `std::__cxx11::` ABI and no libc++ symbols.
            "-nostdinc++",
            b.fmt("-I/usr/include/c++/{s}", .{gxxver}),
            b.fmt("-I/usr/include/{s}-linux-gnu/c++/{s}", .{ host_arch, gxxver }),
        }) catch @panic("OOM");
    }
    // clang_shim.cpp is ALWAYS compiled with `zig c++` into a standalone object,
    // then linked into `mod` — one compile path for every host. The .cpp must not
    // be fed to the module: a C++ source in a linked module puts the
    // whole compilation into zig's libc++ mode (force-links `-lc++` and prepends
    // zig's bundled `libcxx/include` as an explicit `-isystem` ahead of ours,
    // which not even `-nostdinc++` dislodges). That's fine on macOS — Homebrew
    // LLVM is libc++, which is also `zig c++`'s default — but breaks on Linux,
    // where apt's libclang-cpp is libstdc++ (1170+ `std::__cxx11::` exports, zero
    // libc++): the shim would emit `std::__1::` symbols absent from the lib →
    // undefined-symbol link errors. A standalone `zig c++` compile is not in
    // libc++ mode, so the Linux `-nostdinc++` + system libstdc++ `-isystem` flags
    // (appended to cpp_flags above) take effect and the object matches
    // libclang-cpp's ABI, with no `__1` symbols. macOS, lacking those flags,
    // gets zig's default libc++ — matching Homebrew. Same mechanism, both hosts.
    {
        const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "c++" });
        // Keep this standalone compile on mod's target query; otherwise it can
        // detect the host independently and produce an incompatible object.
        cc.addArgs(&.{
            "-target",
            target.query.zigTriple(b.allocator) catch @panic("OOM"),
            b.fmt("-mcpu={s}", .{target.query.serializeCpuAlloc(b.allocator) catch @panic("OOM")}),
        });
        cc.addArgs(cpp_flags.items);
        cc.addPrefixedDirectoryArg("-I", b.path(".")); // for clang_shim.h
        cc.addArg("-c");
        cc.addFileArg(b.path("clang_shim.cpp"));
        cc.addArg("-o");
        const shim_obj = cc.addOutputFileArg("clang_shim.o");
        // The cache hashes the path of the `-I` directory, not the headers in
        // it: the dependency file is what makes a change to clang_shim.h (or
        // to an LLVM header) compile the object again.
        cc.addArgs(&.{ "-MD", "-MF" });
        _ = cc.addDepFileOutputArg("clang_shim.d");
        mod.addObjectFile(shim_obj);
    }

    if (static_llvm) {
        if (target_os == .windows) {
            for (libFileNames(b, lib_dir, "LLVM", ".lib")) |file| {
                mod.linkSystemLibrary(file[0 .. file.len - ".lib".len], .{ .preferred_link_mode = .static });
            }
            // Windows system libraries LLVM depends on
            const win_syslibs = [_][]const u8{
                "advapi32", "shell32", "ole32", "uuid",
                "psapi",    "version", "ntdll", "ws2_32",
                "dbghelp",  "msvcprt",
            };
            for (&win_syslibs) |syslib| {
                mod.linkSystemLibrary(syslib, .{});
            }
        } else {
            // Unix target: query llvm-config for the static libraries needed
            const libs_raw = std.mem.trim(u8, b.run(&.{ llvm_config, "--libs", "--link-static" }), " \t\n\r");
            var libs_it = std.mem.tokenizeAny(u8, libs_raw, " \t\n\r");
            while (libs_it.next()) |flag| {
                if (flag.len > 2 and std.mem.startsWith(u8, flag, "-l")) {
                    mod.linkSystemLibrary(flag[2..], .{ .preferred_link_mode = .static });
                }
            }

            // Clang static libraries (for clang_shim: header parsing + C compilation)
            for (libFileNames(b, lib_dir, "libclang", ".a")) |file| {
                mod.linkSystemLibrary(file["lib".len .. file.len - ".a".len], .{ .preferred_link_mode = .static });
            }

            // System libraries LLVM depends on — link statically where possible.
            // Add homebrew lib paths for static archives.
            if (builtin.os.tag == .macos) {
                const homebrew_static_paths = [_][]const u8{
                    "/opt/homebrew/opt/zlib/lib",
                    "/opt/homebrew/opt/zstd/lib",
                    "/opt/homebrew/opt/ncurses/lib",
                };
                for (&homebrew_static_paths) |p| {
                    mod.addLibraryPath(.{ .cwd_relative = p });
                }
            }

            const syslibs_raw = std.mem.trim(u8, b.run(&.{ llvm_config, "--system-libs", "--link-static" }), " \t\n\r");
            var syslibs_it = std.mem.tokenizeAny(u8, syslibs_raw, " \t\n\r");
            while (syslibs_it.next()) |flag| {
                if (flag.len > 2 and std.mem.startsWith(u8, flag, "-l")) {
                    const name = flag[2..];
                    // Skip xml2 — only used by LLVM's Windows manifest parser (not needed)
                    if (std.mem.eql(u8, name, "xml2")) continue;
                    // Skip m — part of libSystem on macOS, libc on Linux
                    if (std.mem.eql(u8, name, "m")) continue;
                    mod.linkSystemLibrary(name, .{ .preferred_link_mode = .static });
                }
            }

            // On Linux, add the multiarch system library directory so LLVM's
            // system-lib dependencies (zstd, tinfo, xml2) are found by the linker.
            if (builtin.os.tag == .linux) {
                const multiarch = @tagName(builtin.cpu.arch) ++ "-linux-gnu";
                mod.addLibraryPath(.{ .cwd_relative = "/usr/lib/" ++ multiarch });
            }
        }
    } else {
        mod.linkSystemLibrary("LLVM-22", .{});
        mod.linkSystemLibrary("clang-cpp", .{});
    }
    // LLVM is C++: link the C++ standard library that clang_shim.cpp compiles
    // against. Linux apt LLVM is libstdc++, macOS Homebrew LLVM is libc++, and
    // the static Windows link takes msvcprt above.
    if (system_libstdcxx) {
        // Link the REAL system libstdc++ to match apt's libclang-cpp and the
        // clang_shim object (both libstdc++). `linkSystemLibrary("stdc++")`
        // does not work here: zig special-cases C++ stdlib names
        // (`isLibCxxLibName`) and silently rewrites that into its OWN libc++
        // (`-lc++`) — the wrong ABI, and it never links the real lib. So pull
        // the .so in by path (the `g++ -print-file-name` symlink → .so.6).
        const libstdcxx = std.mem.trim(u8, b.run(&.{ "g++", "-print-file-name=libstdc++.so" }), " \t\r\n");
        mod.addObjectFile(.{ .cwd_relative = libstdcxx });
    } else if (target_os != .windows) {
        mod.link_libcpp = true;
    }

    const exe = b.addExecutable(.{
        .name = "sx",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "sx", .module = mod },
                .{ .name = "build_options", .module = build_opts_mod },
            },
        }),
    });
    mod.addImport("build_options", build_opts_mod);
    mod.addAnonymousImport("wasm_shell.html", .{ .root_source_file = b.path("library/modules/platform/wasm_shell.html") });

    // The JIT resolves these C runtime entry points via dlsym, and AOT output
    // picks them up via an auto-injected c_import. Pin them on every binary
    // that runs JIT code (exe and mod_tests) so non-Debug dead-strip cannot
    // drop symbols without a static Zig reference. `-u` matches the mangled
    // name, and Mach-O prefixes C symbols with `_`.
    // Covered by tests/jit_symbols_retained.sh.
    const u_prefix: []const u8 = if (target_os == .macos) "_" else "";
    const jit_dlsym_symbols = [_][]const u8{
        "sx_trace_push",
        "sx_trace_clear",
        "sx_trace_len",
        "sx_trace_frame_at",
        "sx_trace_truncated",
        "sx_trace_report_unhandled",
        "sx_trace_swap",
        "sx_jni_env_tl_get",
        "sx_jni_env_tl_set",
        "sx_fiber_worker",
        "sx_fiber_set_worker",
    };
    for (jit_dlsym_symbols) |sym| {
        exe.forceUndefinedSymbol(b.fmt("{s}{s}", .{ u_prefix, sym }));
    }
    if (target_os == .linux) {
        exe.rdynamic = true;
        exe.root_module.addRPathSpecial("$ORIGIN/../lib");
    } else if (target_os == .macos) {
        exe.headerpad_max_install_names = true;
        exe.root_module.addRPathSpecial("@loader_path/../lib");
    }

    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);
    const sx_step = b.step("sx", "Build and install zig-out/bin/sx only");
    sx_step.dependOn(&install_exe.step);

    // Install the stdlib alongside the binary so `<prefix>/bin/sx` finds
    // `<prefix>/library/modules/...` via the install-layout fallback in
    // `src/imports.zig::discoverStdlibPaths`.
    const install_library = b.addInstallDirectory(.{
        .source_dir = b.path("library"),
        .install_dir = .prefix,
        .install_subdir = "library",
    });
    b.getInstallStep().dependOn(&install_library.step);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Corpus paths for the corpus tests (src/lsp/corpus_sweep.test.zig — the
    // in-process analyzer sweep — and src/corpus_run.test.zig — the end-to-end
    // example runner). Inject the absolute corpus dir + the installed `sx`
    // binary path at configure time so the tests are CWD-independent; the
    // runner still ENUMERATES the directory contents at runtime, so new
    // examples are covered with no test edit.
    const library_dir = b.path("library").getPath(b);
    const corpus_opts = b.addOptions();
    corpus_opts.addOption([]const u8, "examples_dir", b.path("examples").getPath(b));
    corpus_opts.addOption([]const u8, "library_dir", library_dir);
    // Absolute path to the installed `sx` binary the corpus runner spawns per
    // example. The runner test depends on the install step (below) so this
    // exists — and so the sibling library/ tree the binary loads is in place.
    corpus_opts.addOption([]const u8, "sx_exe", b.getInstallPath(.bin, "sx"));
    // src/cli.test.zig runs `zig build` in this checkout.
    corpus_opts.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    corpus_opts.addOption([]const u8, "build_root", b.path("").getPath(b));
    // A nested `zig build` in a test passes these arguments, so that its
    // install step reuses this build's sx and does not install another over
    // it.
    var configure_args: std.ArrayList([]const u8) = .empty;
    configure_args.appendSlice(b.allocator, &.{ "--prefix", b.install_prefix, b.fmt("-Doptimize={t}", .{optimize}) }) catch @panic("OOM");
    configure_args.appendSlice(b.allocator, installOptionArgs(b.allocator, &b.user_input_options) catch @panic("OOM")) catch @panic("OOM");
    corpus_opts.addOption([]const []const u8, "configure_args", configure_args.items);
    // One module for every importer: the LSP sweep imports it next to `sx`,
    // and a compilation rejects one file in two modules.
    const corpus_paths_mod = corpus_opts.createModule();
    mod.addImport("corpus_paths", corpus_paths_mod);

    // Passed to `run_corpus` as runtime argv rather than `corpus_paths` so
    // toggling them does not recompile `sx`, `mod_tests`, or `corpus`.
    const update_goldens = b.option(
        bool,
        "update-goldens",
        "Regenerate example snapshots instead of verifying them (use with `zig build test`)",
    ) orelse false;
    const name_filter = b.option(
        []const u8,
        "name",
        "Run only the named example(s): comma-separated repo-relative .sx paths, directories or globs with * and ? (e.g. examples/0213-foo.sx,examples/std,examples/http/*keep-alive*)",
    );
    const corpus_jobs = b.option(u32, "jobs", "Worker threads of the example sweep (default: SX_CORPUS_JOBS, else cores - 2)");
    const corpus_shard = b.option([]const u8, "shard", "Run part k of N of the example sweep, as k/N (e.g. 2/4)");
    const corpus_fail_fast = b.option(bool, "fail-fast", "Stop the example sweep at its first failure") orelse false;
    const corpus_timings = b.option(bool, "timings", "Print the 10 slowest examples of the sweep to stdout") orelse false;
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only the unit tests of the lexer, the compiler and build.zig whose names contain a filter",
    ) orelse &.{};

    const mod_tests = b.addTest(.{
        .root_module = mod,
        .filters = test_filters,
    });
    for (jit_dlsym_symbols) |sym| {
        mod_tests.forceUndefinedSymbol(b.fmt("{s}{s}", .{ u_prefix, sym }));
    }
    if (target_os == .linux) mod_tests.rdynamic = true;
    const run_mod_tests = b.addRunArtifact(mod_tests);
    run_mod_tests.setEnvironmentVariable("SX_STDLIB_PATH", library_dir);
    // Tests in src/corpus_run.test.zig, src/cli.test.zig and
    // src/bench_report.test.zig spawn the installed `sx`, so the mod test
    // binary must not run until `zig-out/bin/sx` + `zig-out/library` are
    // installed.
    run_mod_tests.step.dependOn(b.getInstallStep());

    const lex_tests = b.addTest(.{
        .root_module = lexmod,
        .filters = test_filters,
    });
    const run_lex_tests = b.addRunArtifact(lex_tests);

    const build_tests = b.addTest(.{
        .name = "build",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build.zig"),
            .target = b.graph.host,
        }),
        .filters = test_filters,
    });
    const run_build_tests = b.addRunArtifact(build_tests);

    const fmt_check = b.addFmt(.{
        .paths = &.{ "build.zig", "build.zig.zon", "bench", "src" },
        .check = true,
    });

    const unit_step = b.step("test-unit", "Install sx, run the unit tests of the lexer, the compiler and build.zig, and check the Zig formatting");
    unit_step.dependOn(b.getInstallStep());
    unit_step.dependOn(&run_lex_tests.step);
    unit_step.dependOn(&run_mod_tests.step);
    unit_step.dependOn(&run_build_tests.step);
    unit_step.dependOn(&fmt_check.step);

    const fmt_step = b.step("test-fmt", "Check the Zig formatting");
    fmt_step.dependOn(&fmt_check.step);

    const lsp_sweep_tests = b.addTest(.{
        .name = "lsp-sweep",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lsp/corpus_sweep.test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "sx", .module = mod },
                .{ .name = "corpus_paths", .module = corpus_paths_mod },
            },
        }),
    });
    const run_lsp_sweep = b.addRunArtifact(lsp_sweep_tests);
    // The sweep reads examples/ and library/, and the build cache does not
    // track them: the run must not be a cache hit.
    run_lsp_sweep.has_side_effects = true;
    const lsp_step = b.step("test-lsp", "Analyze every example with the LSP document store");
    lsp_step.dependOn(&run_lsp_sweep.step);

    // The example sweep is the `main` of src/corpus_run.test.zig, built as its
    // own executable, and its run inherits stdio. The build runner shows the
    // stderr of a test binary only when it ends, and draws no progress on a
    // pipe: only an inherited run puts the sweep's progress lines on a pipe
    // while it runs. An inherited run also runs on each `zig build test`,
    // which the sweep needs: it reads examples/ and library/, and the build
    // cache does not track them.
    const corpus = b.addExecutable(.{
        .name = "corpus",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/corpus_run.test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    corpus.root_module.addImport("corpus_paths", corpus_paths_mod);
    const run_corpus = b.addRunArtifact(corpus);
    if (update_goldens) run_corpus.addArg("--update-goldens");
    if (name_filter) |filter| run_corpus.addArgs(&.{ "--name", filter });
    if (corpus_jobs) |jobs| run_corpus.addArgs(&.{ "--jobs", b.fmt("{d}", .{jobs}) });
    if (corpus_shard) |shard| run_corpus.addArgs(&.{ "--shard", shard });
    if (corpus_fail_fast) run_corpus.addArg("--fail-fast");
    if (corpus_timings) run_corpus.addArg("--timings");
    run_corpus.stdio = .inherit;
    run_corpus.setEnvironmentVariable("SX_STDLIB_PATH", library_dir);
    run_corpus.step.dependOn(b.getInstallStep());
    const corpus_step = b.step("test-corpus", "Run every example and compare it with its snapshots");
    corpus_step.dependOn(&run_corpus.step);

    const stage3_tests = b.addTest(.{
        .name = "stage3-driver",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/stage3_driver.test.zig"),
            .target = b.graph.host,
            .link_libc = true,
            .imports = &.{.{ .name = "corpus_paths", .module = corpus_paths_mod }},
        }),
    });
    const run_stage3_tests = b.addRunArtifact(stage3_tests);
    // The tests read bootstrap/, compiler/ and library/, and the build cache
    // does not track them: the run must not be a cache hit.
    run_stage3_tests.has_side_effects = true;
    run_stage3_tests.setEnvironmentVariable("SX_STDLIB_PATH", library_dir);
    run_stage3_tests.step.dependOn(b.getInstallStep());
    const stage3_step = b.step("test-stage3", "Build compiler/driver/main.sx with the arm64 and the x86_64 Stage 3 compiler");
    stage3_step.dependOn(&run_stage3_tests.step);

    const selfhost_lsp_tests = b.addTest(.{
        .name = "selfhost-lsp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/selfhost_lsp.test.zig"),
            .target = b.graph.host,
            .link_libc = true,
            .imports = &.{.{ .name = "corpus_paths", .module = corpus_paths_mod }},
        }),
    });
    const run_selfhost_lsp_tests = b.addRunArtifact(selfhost_lsp_tests);
    // The test builds compiler/ and library/, and the build cache does not
    // track them: the run must not be a cache hit.
    run_selfhost_lsp_tests.has_side_effects = true;
    run_selfhost_lsp_tests.setEnvironmentVariable("SX_STDLIB_PATH", library_dir);
    run_selfhost_lsp_tests.step.dependOn(b.getInstallStep());
    const selfhost_lsp_step = b.step("test-selfhost-lsp", "Build compiler/driver/main.sx and run an editor session on its lsp command");
    selfhost_lsp_step.dependOn(&run_selfhost_lsp_tests.step);

    // The path layer reaches for the OS stat structs, which zig defines per
    // target — `std.c.Stat` and `std.posix.Stat` are `void` on linux, so a
    // host-target build alone cannot tell whether that code still compiles
    // on another OS. Semantically analyze it against Linux, macOS and Windows
    // targets on every host. The root (src/imports.cross_check.zig)
    // references only the path decls, so this needs libc and nothing else:
    // no LLVM headers, no link step.
    const cross_step = b.step("test-cross", "Analyze the path layer against x86_64 and aarch64 Linux, aarch64 macOS and x86_64 Windows");
    const cross_targets = [_]std.Target.Query{
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu },
        .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu },
        .{ .cpu_arch = .aarch64, .os_tag = .macos },
        .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    };
    for (cross_targets) |query| {
        const imports_cross_check = b.addObject(.{
            .name = b.fmt("imports-cross-check-{s}", .{query.zigTriple(b.allocator) catch @panic("OOM")}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/imports.cross_check.zig"),
                .target = b.resolveTargetQuery(query),
                .optimize = .Debug,
                .link_libc = true,
            }),
        });
        cross_step.dependOn(&imports_cross_check.step);
    }

    // The comptime-evaluation suspension substrate switches stacks under a full
    // register clobber, so its correctness is a CODEGEN property: a Debug build
    // spills everything and can never observe a register the switch destroys.
    const async_step = b.step("test-async", "Run the comptime suspension tests in ReleaseFast and ReleaseSmall");
    for ([_]std.builtin.OptimizeMode{ .ReleaseFast, .ReleaseSmall }) |mode| {
        const async_substrate_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ir/comptime_async.test.zig"),
                .target = target,
                .optimize = mode,
            }),
        });
        async_step.dependOn(&b.addRunArtifact(async_substrate_tests).step);
    }

    // The self-test runs the corpus comparison on its fixtures with candidates
    // that inject each fault, and checks that the comparison applies each
    // `.build` directive that src/corpus_run.test.zig reads.
    const run_corpus_parity = b.addSystemCommand(&.{"python3"});
    run_corpus_parity.addFileArg(b.path("tests/selfhost_corpus_parity.py"));
    run_corpus_parity.addArgs(&.{ "--self-test", "--reference", b.getInstallPath(.bin, "sx") });
    run_corpus_parity.has_side_effects = true;
    run_corpus_parity.expectExitCode(0);
    run_corpus_parity.step.dependOn(b.getInstallStep());
    const corpus_parity_step = b.step("test-corpus-parity", "Run the self-test of tests/selfhost_corpus_parity.py");
    corpus_parity_step.dependOn(&run_corpus_parity.step);

    const run_library_tests = b.addSystemCommand(&.{ b.getInstallPath(.bin, "sx"), "test", library_dir });
    run_library_tests.setEnvironmentVariable("SX_STDLIB_PATH", library_dir);
    run_library_tests.step.dependOn(b.getInstallStep());
    const lib_step = b.step("test-lib", "Run `sx test library` with the installed sx");
    lib_step.dependOn(&run_library_tests.step);

    const test_step = b.step("test", "Run test-unit, test-lsp, test-corpus, test-corpus-parity, test-stage3, test-selfhost-lsp, test-cross, test-async and test-fmt");
    for ([_]*std.Build.Step{ unit_step, lsp_step, corpus_step, corpus_parity_step, stage3_step, selfhost_lsp_step, cross_step, async_step, fmt_step }) |step| {
        test_step.dependOn(step);
    }
}

/// The LLVM 22 prefix of the host's package manager: Homebrew on macOS, whose
/// prefix differs per CPU, the LLVM installer on Windows, and apt.llvm.org on
/// Linux. A Linux host without the apt layout can hold a Homebrew layout at
/// /opt/homebrew/opt/llvm@22. A candidate counts only when it holds the LLVM C
/// headers.
fn defaultLlvmPrefix(io: std.Io) []const u8 {
    const candidates: []const []const u8 = switch (builtin.os.tag) {
        .macos => switch (builtin.cpu.arch) {
            .aarch64 => &.{"/opt/homebrew/opt/llvm@22"},
            else => &.{"/usr/local/opt/llvm@22"},
        },
        .windows => &.{"C:\\Program Files\\LLVM"},
        else => &.{ "/usr/lib/llvm-22", "/opt/homebrew/opt/llvm@22" },
    };
    for (candidates) |prefix| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const core_h = std.fmt.bufPrint(&buf, "{s}/include/llvm-c/Core.h", .{prefix}) catch continue;
        std.Io.Dir.accessAbsolute(io, core_h, .{}) catch continue;
        return prefix;
    }
    return candidates[0];
}

/// The names of the entries of `dir_path` that start with `prefix` and end
/// with `suffix`, sorted. Stops the build when no entry matches.
fn libFileNames(b: *std.Build, dir_path: []const u8, prefix: []const u8, suffix: []const u8) []const []const u8 {
    const io = b.graph.io;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err|
        std.process.fatal("unable to open the LLVM library directory '{s}': {t}", .{ dir_path, err });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |err| std.process.fatal("unable to read the LLVM library directory '{s}': {t}", .{ dir_path, err })) |entry| {
        if (entry.kind == .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, prefix) or !std.mem.endsWith(u8, entry.name, suffix)) continue;
        names.append(b.allocator, b.dupe(entry.name)) catch @panic("OOM");
    }
    if (names.items.len == 0)
        std.process.fatal("the LLVM library directory '{s}' holds no '{s}*{s}' library", .{ dir_path, prefix, suffix });
    std.mem.sort([]const u8, names.items, {}, lessThanBytes);
    return names.items;
}

fn lessThanBytes(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

/// The `-D` options other than `-Doptimize` that select the installed sx.
/// `build` passes the resolved `-Doptimize`, which `--release` also sets.
const install_option_names = [_][]const u8{ "target", "cpu", "ofmt", "dynamic-linker", "version", "verify-lookup-memo", "static-llvm", "llvm-prefix" };

/// The arguments that give a nested `zig build` the options of
/// `install_option_names` that the user gave.
fn installOptionArgs(gpa: std.mem.Allocator, user_input_options: *const @FieldType(std.Build, "user_input_options")) std.mem.Allocator.Error![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    for (install_option_names) |name| {
        const option = user_input_options.get(name) orelse continue;
        try args.append(gpa, switch (option.value) {
            .flag => try std.fmt.allocPrint(gpa, "-D{s}", .{name}),
            .scalar => |value| try std.fmt.allocPrint(gpa, "-D{s}={s}", .{ name, value }),
            // The `b.option` of the name rejected this value (a repeated
            // option gives a list), and the configure fails when `build`
            // returns.
            else => continue,
        });
    }
    return args.toOwnedSlice(gpa);
}

test "a nested zig build gets the options of the installed sx that the user gave, and no other option" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var options: @FieldType(std.Build, "user_input_options") = .init(a);
    try options.put("ofmt", .{ .name = "ofmt", .value = .{ .scalar = "c" }, .used = true });
    try options.put("static-llvm", .{ .name = "static-llvm", .value = .flag, .used = true });
    try options.put("jobs", .{ .name = "jobs", .value = .{ .scalar = "4" }, .used = true });
    const args = try installOptionArgs(a, &options);
    try std.testing.expectEqual(2, args.len);
    try std.testing.expectEqualStrings("-Dofmt=c", args[0]);
    try std.testing.expectEqualStrings("-Dstatic-llvm", args[1]);
}
