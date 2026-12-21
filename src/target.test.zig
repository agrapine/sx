const std = @import("std");
const builtin = @import("builtin");
const target = @import("target.zig");
const TargetConfig = target.TargetConfig;

test "optimization levels select matching LLVM and Clang pipelines" {
    try std.testing.expect(TargetConfig.OptLevel.none.toLLVMPassPipeline() == null);
    try std.testing.expectEqualStrings("default<O1>", TargetConfig.OptLevel.less.toLLVMPassPipeline().?);
    try std.testing.expectEqualStrings("default<O2>", TargetConfig.OptLevel.default.toLLVMPassPipeline().?);
    try std.testing.expectEqualStrings("default<O3>", TargetConfig.OptLevel.aggressive.toLLVMPassPipeline().?);

    try std.testing.expectEqualStrings("-O0", TargetConfig.OptLevel.none.toClangFlag());
    try std.testing.expectEqualStrings("-O1", TargetConfig.OptLevel.less.toClangFlag());
    try std.testing.expectEqualStrings("-O2", TargetConfig.OptLevel.default.toClangFlag());
    try std.testing.expectEqualStrings("-O3", TargetConfig.OptLevel.aggressive.toClangFlag());
}

test "a native Linux build compiles C imports against the libc it links" {
    // No `--target`: the shape `sx build` takes on a native Linux host, where
    // the zig backend links a synthesized musl triple. The `@import c` headers
    // must be musl too — glibc's LFS redirects reference open64/stat64/…,
    // which musl does not define.
    const a = std.testing.allocator;
    const native: TargetConfig = .{};

    const ht = (try target.libcHeaderTarget(native, a, .linux)).?;
    defer a.free(ht.triple);
    try std.testing.expect(std.mem.indexOf(u8, ht.triple, "linux-musl") != null);
    try std.testing.expectEqualStrings("musl", ht.layout.linux.abi_suffix);
    try std.testing.expectEqualStrings("generic-musl", ht.layout.linux.generic);
}

test "libcHeaderTarget: an explicit --target keeps its own libc" {
    const a = std.testing.allocator;
    const cross: TargetConfig = .{ .triple = "aarch64-linux-gnu" };

    const ht = (try target.libcHeaderTarget(cross, a, .macos)).?;
    defer a.free(ht.triple);
    try std.testing.expectEqualStrings("aarch64-linux-gnu", ht.triple);
    try std.testing.expectEqualStrings("gnu", ht.layout.linux.abi_suffix);
}

test "libcHeaderLayout: abi and arch spellings follow the link triple" {
    const musl = (try target.libcHeaderLayout("x86_64-linux-musl")).?.linux;
    try std.testing.expectEqualStrings("x86_64", musl.full_arch);
    try std.testing.expectEqualStrings("x86", musl.family_arch);
    try std.testing.expectEqualStrings("musl", musl.abi_suffix);
    try std.testing.expectEqualStrings("generic-musl", musl.generic);

    const gnu = (try target.libcHeaderLayout("aarch64-linux-gnu")).?.linux;
    try std.testing.expectEqualStrings("aarch64", gnu.full_arch);
    try std.testing.expectEqualStrings("aarch64", gnu.family_arch);
    try std.testing.expectEqualStrings("gnu", gnu.abi_suffix);
    try std.testing.expectEqualStrings("generic-glibc", gnu.generic);

    // An unspecified abi is musl — zig's default for a Linux target.
    const bare = (try target.libcHeaderLayout("aarch64-linux")).?.linux;
    try std.testing.expectEqualStrings("musl", bare.abi_suffix);
}

test "libcHeaderLayout: Windows, wasm and Android carry no zig libc header set" {
    try std.testing.expect(try target.libcHeaderLayout("x86_64-windows-gnu") == null);
    try std.testing.expect(try target.libcHeaderLayout("wasm32-unknown-emscripten") == null);
    // Android's bionic headers come from the NDK sysroot.
    try std.testing.expect(try target.libcHeaderLayout("aarch64-linux-android21") == null);
}

test "libcHeaderTarget: macOS takes zig's darwin headers only where no SDK serves them" {
    const a = std.testing.allocator;
    const macos: TargetConfig = .{ .triple = "aarch64-apple-darwin" };

    const ht = (try target.libcHeaderTarget(macos, a, .linux)).?;
    defer a.free(ht.triple);
    try std.testing.expectEqualStrings("aarch64-apple-darwin", ht.triple);
    try std.testing.expect(ht.layout == .darwin);

    try std.testing.expect(try target.libcHeaderTarget(macos, a, .macos) == null);
    const with_sdk: TargetConfig = .{ .triple = "aarch64-apple-darwin", .sysroot = "/sdk/MacOSX.sdk" };
    try std.testing.expect(try target.libcHeaderTarget(with_sdk, a, .linux) == null);
}

test "libcxxDefines: the libc++ macros follow the libc and the OS of the link target" {
    const has = struct {
        fn f(defines: []const []const u8, want: []const u8) bool {
            for (defines) |d| if (std.mem.eql(u8, d, want)) return true;
            return false;
        }
    }.f;
    const gnu = target.libcxxDefines((try target.libcHeaderLayout("x86_64-linux-gnu")).?);
    const musl = target.libcxxDefines((try target.libcHeaderLayout("aarch64-linux-musl")).?);
    const darwin = target.libcxxDefines(.darwin);
    try std.testing.expect(has(gnu, "_LIBCPP_HAS_MUSL_LIBC=0"));
    try std.testing.expect(has(musl, "_LIBCPP_HAS_MUSL_LIBC=1"));
    try std.testing.expect(has(gnu, "_LIBCPP_HAS_TIME_ZONE_DATABASE"));
    try std.testing.expect(!has(darwin, "_LIBCPP_HAS_TIME_ZONE_DATABASE"));
}

test "expandTargetTriple expands shorthands and passes full triples through" {
    const a = std.testing.allocator;

    const wasm = try target.expandTargetTriple(a, "wasm");
    defer a.free(wasm);
    try std.testing.expectEqualStrings("wasm32-unknown-emscripten", wasm);

    const linux_arm = try target.expandTargetTriple(a, "linux-arm");
    defer a.free(linux_arm);
    try std.testing.expectEqualStrings("aarch64-linux-gnu", linux_arm);

    const mac = try target.expandTargetTriple(a, "macos");
    defer a.free(mac);
    try std.testing.expect(std.mem.startsWith(u8, mac, "aarch64-apple-darwin"));
    const mac_version = mac["aarch64-apple-darwin".len..];
    try std.testing.expect(mac_version.len > 0 and std.ascii.isDigit(mac_version[0]));

    const raw = try target.expandTargetTriple(a, "riscv64-linux-gnu");
    defer a.free(raw);
    try std.testing.expectEqualStrings("riscv64-linux-gnu", raw);
}

test "setTarget: a none and a sox shorthand give the bare-metal triple, and only sox is sox" {
    const a = std.testing.allocator;

    var none: TargetConfig = .{};
    try target.setTarget(&none, a, "aarch64-none");
    defer a.free(std.mem.span(none.triple.?));
    try std.testing.expectEqualStrings("aarch64-unknown-none-elf", std.mem.span(none.triple.?));
    try std.testing.expect(none.isNone() and !none.isSox());

    var sox: TargetConfig = .{};
    try target.setTarget(&sox, a, "x86_64-sox");
    defer a.free(std.mem.span(sox.triple.?));
    try std.testing.expectEqualStrings("x86_64-unknown-none-elf", std.mem.span(sox.triple.?));
    try std.testing.expect(sox.isSox() and !sox.isNone());
}

test "setTarget: x86_64-uefi gives the UEFI triple, a freestanding target whose C convention is Microsoft x64" {
    const a = std.testing.allocator;
    var uefi: TargetConfig = .{};
    try target.setTarget(&uefi, a, "x86_64-uefi");
    defer a.free(std.mem.span(uefi.triple.?));
    try std.testing.expectEqualStrings("x86_64-unknown-uefi", std.mem.span(uefi.triple.?));
    try std.testing.expect(uefi.isUefi() and uefi.isFreestanding() and uefi.isWin64());
    try std.testing.expect(!uefi.isNone() and !uefi.isWindows());
    try std.testing.expectEqual(@as(u8, 1), uefi.vaListWords());

    const kernel: TargetConfig = .{ .triple = "x86_64-unknown-none-elf" };
    try std.testing.expect(!kernel.isUefi() and !kernel.isWin64());
}

test "isNone: the none ABI of a macOS triple is not bare metal" {
    const mac: TargetConfig = .{ .triple = "aarch64-macos-none" };
    try std.testing.expect(mac.isMacOS() and !mac.isNone());
}

test "globalAlignLimit: an Apple target caps a global at the page of its arch" {
    try std.testing.expectEqual(@as(?u32, 16384), (TargetConfig{ .triple = "arm64-apple-darwin" }).globalAlignLimit());
    try std.testing.expectEqual(@as(?u32, 4096), (TargetConfig{ .triple = "x86_64-apple-darwin" }).globalAlignLimit());
    try std.testing.expectEqual(@as(?u32, null), (TargetConfig{ .triple = "aarch64-unknown-linux-gnu" }).globalAlignLimit());
}

test "isNone: a UEFI triple with a none component is UEFI, not bare metal" {
    const uefi: TargetConfig = .{ .triple = "x86_64-none-uefi" };
    try std.testing.expect(uefi.isUefi() and !uefi.isNone());
}

test "resolveCpu: an explicit generic stays apart from no --cpu" {
    var generic: TargetConfig = .{ .cpu = "generic", .triple = "aarch64-apple-darwin" };
    try generic.resolveCpu(std.testing.allocator);
    try std.testing.expectEqualStrings("generic", std.mem.span(generic.getCpu()));

    var unspecified: TargetConfig = .{ .triple = "aarch64-apple-darwin" };
    try unspecified.resolveCpu(std.testing.allocator);
    try std.testing.expect(unspecified.cpu == null);
    try std.testing.expectEqualStrings("apple-m1", std.mem.span(unspecified.getCpu()));
}

test "getCpu: apple-m1 only on macOS aarch64 without --cpu" {
    const ios: TargetConfig = .{ .triple = "arm64-apple-ios17.0" };
    try std.testing.expectEqualStrings("generic", std.mem.span(ios.getCpu()));
    const linux: TargetConfig = .{ .triple = "aarch64-linux-gnu" };
    try std.testing.expectEqualStrings("generic", std.mem.span(linux.getCpu()));
    const mac_x86: TargetConfig = .{ .triple = "x86_64-apple-darwin" };
    try std.testing.expectEqualStrings("generic", std.mem.span(mac_x86.getCpu()));
}

test "resolveCpu: a CPU of the target stays, and any other name is an error" {
    var named: TargetConfig = .{ .cpu = "x86-64-v3", .triple = "x86_64-linux-gnu" };
    try named.resolveCpu(std.testing.allocator);
    try std.testing.expectEqualStrings("x86-64-v3", std.mem.span(named.cpu.?));
    try std.testing.expect(named.features == null);

    var foreign: TargetConfig = .{ .cpu = "x86-64-v3", .triple = "aarch64-linux-gnu" };
    try std.testing.expectError(error.UnknownCpu, foreign.resolveCpu(std.testing.allocator));
    var unknown: TargetConfig = .{ .cpu = "bogus", .triple = "x86_64-linux-gnu" };
    try std.testing.expectError(error.UnknownCpu, unknown.resolveCpu(std.testing.allocator));
    var empty: TargetConfig = .{ .cpu = "", .triple = "x86_64-linux-gnu" };
    try std.testing.expectError(error.EmptyCpu, empty.resolveCpu(std.testing.allocator));
}

test "baselineHasFeature: the subtarget of the CPU answers, and an unknown feature is null" {
    const generic: TargetConfig = .{ .triple = "x86_64-linux-gnu" };
    try std.testing.expectEqual(@as(?bool, true), generic.baselineHasFeature("sse2"));
    try std.testing.expectEqual(@as(?bool, false), generic.baselineHasFeature("pclmul"));
    try std.testing.expectEqual(@as(?bool, null), generic.baselineHasFeature("no-such-feature"));
    const v3: TargetConfig = .{ .triple = "x86_64-linux-gnu", .cpu = "x86-64-v3" };
    try std.testing.expectEqual(@as(?bool, true), v3.baselineHasFeature("avx2"));
    const mac: TargetConfig = .{ .triple = "aarch64-apple-darwin" };
    try std.testing.expectEqual(@as(?bool, true), mac.baselineHasFeature("crc"));
    const linux_arm: TargetConfig = .{ .triple = "aarch64-linux-gnu" };
    try std.testing.expectEqual(@as(?bool, false), linux_arm.baselineHasFeature("crc"));
}

test "resolveCpu: native is the host CPU, with features only where the host gives them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var native: TargetConfig = .{ .cpu = "native" };
    try native.resolveCpu(arena.allocator());
    const cpu = std.mem.span(native.cpu.?);
    try std.testing.expect(cpu.len > 0);
    try std.testing.expect(!std.mem.eql(u8, cpu, "native"));
    if (native.features) |features| try std.testing.expect(std.mem.span(features).len > 0);
}

test "resolveCpu: native for a target of another architecture is an error" {
    var foreign: TargetConfig = .{
        .cpu = "native",
        .triple = if (builtin.cpu.arch == .x86_64) "aarch64-linux-gnu" else "x86_64-linux-gnu",
    };
    try std.testing.expectError(error.NativeCpuForeignArch, foreign.resolveCpu(std.testing.allocator));
}

test "computeCacheKey: the resolved CPU and the features vary the key" {
    var imports = std.StringHashMap([:0]const u8).init(std.testing.allocator);
    defer imports.deinit();
    const src: [:0]const u8 = "main :: () { }";
    const mac_default = target.computeCacheKey(src, &imports, 0, .{ .triple = "aarch64-apple-darwin" }, 1);
    const mac_m1 = target.computeCacheKey(src, &imports, 0, .{ .triple = "aarch64-apple-darwin", .cpu = "apple-m1" }, 1);
    const mac_generic = target.computeCacheKey(src, &imports, 0, .{ .triple = "aarch64-apple-darwin", .cpu = "generic" }, 1);
    try std.testing.expectEqual(mac_default, mac_m1);
    try std.testing.expect(mac_default != mac_generic);

    const linux_default = target.computeCacheKey(src, &imports, 0, .{ .triple = "x86_64-linux-gnu" }, 1);
    const linux_generic = target.computeCacheKey(src, &imports, 0, .{ .triple = "x86_64-linux-gnu", .cpu = "generic" }, 1);
    const linux_avx2 = target.computeCacheKey(src, &imports, 0, .{ .triple = "x86_64-linux-gnu", .features = "+avx2" }, 1);
    try std.testing.expectEqual(linux_default, linux_generic);
    try std.testing.expect(linux_default != linux_avx2);
}

test "computeCacheKey: a sox target and a none target of one triple vary the key" {
    var imports = std.StringHashMap([:0]const u8).init(std.testing.allocator);
    defer imports.deinit();
    const src: [:0]const u8 = "main :: () { }";
    const none = target.computeCacheKey(src, &imports, 0, .{ .triple = "aarch64-unknown-none-elf" }, 1);
    const sox = target.computeCacheKey(src, &imports, 0, .{ .triple = "aarch64-unknown-none-elf", .sox = true }, 1);
    try std.testing.expect(none != sox);
}

test "computeCacheKey: the code model, the relocation model and --no-builtins vary the key" {
    var imports = std.StringHashMap([:0]const u8).init(std.testing.allocator);
    defer imports.deinit();
    const src: [:0]const u8 = "main :: () { }";
    const triple = "x86_64-unknown-none-elf";
    const plain = target.computeCacheKey(src, &imports, 0, .{ .triple = triple }, 1);
    try std.testing.expect(plain != target.computeCacheKey(src, &imports, 0, .{ .triple = triple, .code_model = .kernel }, 1));
    try std.testing.expect(plain != target.computeCacheKey(src, &imports, 0, .{ .triple = triple, .reloc_model = .static }, 1));
    try std.testing.expect(plain != target.computeCacheKey(src, &imports, 0, .{ .triple = triple, .no_builtins = true }, 1));
}

test "takesCodeModel: AArch64 has no kernel model and has the tiny model on ELF alone, and x86-64 has no tiny model" {
    try std.testing.expect(!(TargetConfig{ .triple = "aarch64-unknown-none-elf", .code_model = .kernel }).takesCodeModel());
    try std.testing.expect((TargetConfig{ .triple = "aarch64-unknown-none-elf", .code_model = .tiny }).takesCodeModel());
    try std.testing.expect(!(TargetConfig{ .triple = "aarch64-apple-darwin", .code_model = .tiny }).takesCodeModel());
    try std.testing.expect(!(TargetConfig{ .triple = "aarch64-unknown-uefi", .code_model = .tiny }).takesCodeModel());
    try std.testing.expect((TargetConfig{ .triple = "x86_64-unknown-none-elf", .code_model = .kernel }).takesCodeModel());
    try std.testing.expect(!(TargetConfig{ .triple = "x86_64-unknown-none-elf", .code_model = .tiny }).takesCodeModel());
}

test "takesCodeModel: AArch64 ELF takes the large model with a static relocation model alone" {
    try std.testing.expect(!(TargetConfig{ .triple = "aarch64-unknown-none-elf", .code_model = .large }).takesCodeModel());
    try std.testing.expect((TargetConfig{ .triple = "aarch64-unknown-none-elf", .code_model = .large, .reloc_model = .static }).takesCodeModel());
    try std.testing.expect((TargetConfig{ .triple = "aarch64-apple-darwin", .code_model = .large }).takesCodeModel());
}

test "parseCodegenFlag reads the codegen flags and their values, and refuses an unknown model" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = [_][]const u8{ "--features", "+lse,-neon", "--code-model", "small", "--reloc-model", "static", "--no-builtins", "--opt" };
    var tc: TargetConfig = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (!try target.parseCodegenFlag(&tc, a, &args, &i)) break;
    }
    try std.testing.expectEqual(@as(usize, 7), i);
    try std.testing.expectEqualStrings("+lse,-neon", std.mem.span(tc.getFeatures()));
    try std.testing.expectEqual(TargetConfig.CodeModel.small, tc.code_model);
    try std.testing.expectEqual(TargetConfig.RelocModel.static, tc.reloc_model);
    try std.testing.expect(tc.no_builtins);

    const bad = [_][]const u8{ "--code-model", "medium" };
    var j: usize = 0;
    try std.testing.expectError(error.UnknownCodeModel, target.parseCodegenFlag(&tc, a, &bad, &j));
}

test "resolveCpu: the --features list follows the features of a native CPU" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var native: TargetConfig = .{ .cpu = "native", .features = "-crc" };
    try native.resolveCpu(arena.allocator());
    try std.testing.expect(std.mem.endsWith(u8, std.mem.span(native.getFeatures()), "-crc"));
}

test "bareMetalLinkArgv: a static ELF with no C library, 4 KiB pages, the linker script and the entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var argv = std.ArrayList([]const u8).empty;
    const tc: TargetConfig = .{
        .triple = "aarch64-unknown-none-elf",
        .linker_script = "kernel.ld",
        .entry = "_start",
        .lib_paths = &.{"lib"},
        .extra_link_flags = &.{"--gc-sections -Map=kernel.map"},
    };
    try target.bareMetalLinkArgv(&argv, a, &.{ "zig", "ld.lld" }, "main.o", &.{"boot.o"}, "kernel.elf", &.{"k"}, tc);
    const want = [_][]const u8{
        "zig", "ld.lld",     "-static", "--nostdlib", "-z",            "max-page-size=4096",
        "-T",  "kernel.ld",  "-e",      "_start",     "main.o",        "boot.o",
        "-o",  "kernel.elf", "-Llib",   "-lk",        "--gc-sections", "-Map=kernel.map",
    };
    try std.testing.expectEqual(want.len, argv.items.len);
    for (want, argv.items) |w, got| try std.testing.expectEqualStrings(w, got);
}

test "uefiLinkArgv: an EFI application with no C library and the entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var argv = std.ArrayList([]const u8).empty;
    const tc: TargetConfig = .{
        .triple = "x86_64-unknown-uefi",
        .entry = "efi_main",
        .lib_paths = &.{"lib"},
        .extra_link_flags = &.{"/debug"},
    };
    try target.uefiLinkArgv(&argv, a, &.{ "zig", "lld-link" }, "main.o", &.{"boot.o"}, "BOOTX64.EFI", &.{"k"}, tc);
    const want = [_][]const u8{
        "zig",              "lld-link", "/subsystem:efi_application", "/nodefaultlib", "/entry:efi_main",
        "/out:BOOTX64.EFI", "main.o",   "boot.o",                     "/libpath:lib",  "k.lib",
        "/debug",
    };
    try std.testing.expectEqual(want.len, argv.items.len);
    for (want, argv.items) |w, got| try std.testing.expectEqualStrings(w, got);
}

test "androidLinkArgv: a shared library on 16 KiB pages, keeping the NativeActivity glue's entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var argv = std.ArrayList([]const u8).empty;
    const tc: TargetConfig = .{
        .triple = "aarch64-linux-android26",
        .lib_paths = &.{"lib"},
        .extra_link_flags = &.{"-lc++_shared"},
    };
    try target.androidLinkArgv(&argv, a, "clang", "main.o", "glue.o", &.{"c.o"}, "libapp.so", tc);
    const want = [_][]const u8{
        "clang",                      "-target", "aarch64-linux-android26",  "-shared", "-fPIC",
        "-Wl,-z,max-page-size=16384", "-u",      "ANativeActivity_onCreate", "main.o",  "glue.o",
        "c.o",                        "-o",      "libapp.so",                "-Llib",   "-llog",
        "-landroid",                  "-lEGL",   "-lGLESv3",                 "-lm",     "-ldl",
        "-lc++_shared",
    };
    try std.testing.expectEqual(want.len, argv.items.len);
    for (want, argv.items) |w, got| try std.testing.expectEqualStrings(w, got);
}

test "cCodegenFlags: C sources take the relocation model, the code model, --no-builtins and the red zone of the sx code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var none = std.ArrayList([:0]const u8).empty;
    try (TargetConfig{ .triple = "x86_64-unknown-none-elf", .reloc_model = .static, .code_model = .kernel, .no_builtins = true }).cCodegenFlags(&none, a);
    const want = [_][]const u8{ "-fno-pic", "-mcmodel=kernel", "-fno-builtin", "-mno-red-zone" };
    try std.testing.expectEqual(want.len, none.items.len);
    for (want, none.items) |w, got| try std.testing.expectEqualStrings(w, got);

    var hosted = std.ArrayList([:0]const u8).empty;
    try (TargetConfig{ .triple = "x86_64-linux-gnu" }).cCodegenFlags(&hosted, a);
    try std.testing.expectEqual(@as(usize, 0), hosted.items.len);
}

test "cCodegenFlags: C sources of a UEFI target call no __chkstk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var uefi = std.ArrayList([:0]const u8).empty;
    try (TargetConfig{ .triple = "x86_64-unknown-uefi" }).cCodegenFlags(&uefi, a);
    try std.testing.expectEqual(@as(usize, 1), uefi.items.len);
    try std.testing.expectEqualStrings("-mno-stack-arg-probe", uefi.items[0]);
}

test "computeCacheKey: a field value does not stand for the next field" {
    var imports = std.StringHashMap([:0]const u8).init(std.testing.allocator);
    defer imports.deinit();
    const src: [:0]const u8 = "main :: () { }";
    const cpu_x = target.computeCacheKey(src, &imports, 0, .{ .triple = "x86_64-linux-gnu", .cpu = "x86-64-v3", .features = "" }, 1);
    const features_x = target.computeCacheKey(src, &imports, 0, .{ .triple = "x86_64-linux-gnu", .cpu = "", .features = "x86-64-v3" }, 1);
    try std.testing.expect(cpu_x != features_x);
}

test "defaultTargetTriple returns the same process-lifetime slice across calls" {
    const first = target.defaultTargetTriple();
    try std.testing.expect(first.len > 0);
    const second = target.defaultTargetTriple();
    try std.testing.expectEqual(first.ptr, second.ptr);
    try std.testing.expectEqual(first.len, second.len);
}
