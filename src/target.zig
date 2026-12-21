const std = @import("std");
const builtin = @import("builtin");
const llvm = @import("llvm_api.zig");
const c = llvm.c;
const zig_backend = @import("zig_backend.zig");
const jit_emutls = @import("jit_emutls.zig");

var default_triple: ?[]const u8 = null;
var default_triple_ready: std.atomic.Value(bool) = .init(false);
var default_triple_lock: std.atomic.Mutex = .unlocked;

/// Process-lifetime cache of `LLVMGetDefaultTargetTriple()`.
pub fn defaultTargetTriple() []const u8 {
    if (default_triple_ready.load(.acquire)) return default_triple.?;
    while (!default_triple_lock.tryLock()) {
        std.Thread.yield() catch {};
    }
    defer default_triple_lock.unlock();
    if (default_triple_ready.load(.monotonic)) return default_triple.?;
    // Retained for process lifetime; never disposed.
    const triple: []const u8 = std.mem.span(c.LLVMGetDefaultTargetTriple());
    default_triple = triple;
    default_triple_ready.store(true, .release);
    return triple;
}

/// `c_files` is the key of the C files that the cached entry depends on
/// (`c_import.cFilesKey`).
pub fn computeCacheKey(source: [:0]const u8, import_sources: *const std.StringHashMap([:0]const u8), c_files: u64, target_config: TargetConfig, compiler_hash: u64) u64 {
    const Wyhash = std.hash.Wyhash;
    var key = Wyhash.hash(compiler_hash, source);

    var import_hash: u64 = 0;
    var it = import_sources.iterator();
    while (it.next()) |entry| {
        var h = Wyhash.hash(0, entry.key_ptr.*);
        h = Wyhash.hash(h, entry.value_ptr.*);
        import_hash ^= h;
    }
    key = Wyhash.hash(key, std.mem.asBytes(&import_hash));
    key = Wyhash.hash(key, "\x01cfiles");
    key = Wyhash.hash(key, std.mem.asBytes(&c_files));

    key = Wyhash.hash(key, "\x01triple");
    if (target_config.triple) |t| key = Wyhash.hash(key, std.mem.span(t));
    key = Wyhash.hash(key, "\x01sox");
    key = Wyhash.hash(key, std.mem.asBytes(&target_config.sox));
    key = Wyhash.hash(key, "\x01cpu");
    key = Wyhash.hash(key, std.mem.span(target_config.getCpu()));
    key = Wyhash.hash(key, "\x01features");
    key = Wyhash.hash(key, std.mem.span(target_config.getFeatures()));
    key = Wyhash.hash(key, "\x01opt");
    key = Wyhash.hash(key, std.mem.asBytes(&target_config.opt_level));
    key = Wyhash.hash(key, "\x01codemodel");
    key = Wyhash.hash(key, std.mem.asBytes(&target_config.code_model));
    key = Wyhash.hash(key, "\x01relocmodel");
    key = Wyhash.hash(key, std.mem.asBytes(&target_config.reloc_model));
    key = Wyhash.hash(key, "\x01nobuiltins");
    key = Wyhash.hash(key, std.mem.asBytes(&target_config.no_builtins));
    key = Wyhash.hash(key, "\x01llvm");
    var llvm_major: c_uint = 0;
    var llvm_minor: c_uint = 0;
    var llvm_patch: c_uint = 0;
    c.LLVMGetVersion(&llvm_major, &llvm_minor, &llvm_patch);
    const llvm_version = [3]c_uint{ llvm_major, llvm_minor, llvm_patch };
    key = Wyhash.hash(key, std.mem.asBytes(&llvm_version));

    return key;
}

/// One sx-defined `@JniClass("...")` declaration's Java-source emission.
/// Populated by lowering and surfaced to the sx Android bundler in
/// `library/modules/platform/bundle.sx` via `BuildConfig.jniClass*`,
/// which writes a `.java` file under `<stage>/java/<pkg>/<Cls>.java`,
/// compiles via `javac`, dexes via `d8`, and bundles the resulting
/// `classes.dex` into the APK.
pub const JniClassEmission = struct {
    /// runtime_path of the source decl (e.g. "co/swipelab/sxmain/SxApp").
    /// Splits into package + class name for `<stage>/java/<pkg>/<Class>.java`.
    runtime_path: []const u8,
    /// Pre-rendered Java source bytes (from `jni_java_emit.emitJavaSource`).
    java_source: []const u8,
    /// The fully-qualified Java superclass (`android.app.job.JobService`), by
    /// which the manifest declares the class's component.
    superclass: []const u8,
    /// The decl is the `main = true` Activity the manifest launches.
    is_main: bool,
};

pub const TargetConfig = struct {
    /// Target triple (e.g. "aarch64-apple-darwin"). Null = host default.
    triple: ?[*:0]const u8 = null,
    /// The target is an EL0 program on sox. Its triple is the bare-metal
    /// `<arch>-unknown-none-elf` of a `.none` target, which LLVM compiles for.
    sox: bool = false,
    /// LLVM CPU name (e.g. "x86-64-v3", "apple-m1"). Null = no `--cpu`, which
    /// `getCpu` answers with the default CPU of the target. `--cpu native`
    /// becomes the host's name and features (`resolveCpu`).
    cpu: ?[*:0]const u8 = null,
    /// CPU features string (e.g. "+avx2,-sse4a"). Null = "".
    features: ?[*:0]const u8 = null,
    /// Optimization level.
    opt_level: OptLevel = .default,
    /// The LLVM code model (`--code-model`). `.default` is the choice of the
    /// target.
    code_model: CodeModel = .default,
    /// The relocation model (`--reloc-model`).
    reloc_model: RelocModel = .pic,
    /// LLVM takes no call as a call of a C library function that it knows
    /// (`--no-builtins`): it does not fold, replace or form such calls.
    no_builtins: bool = false,
    /// The linker script of a `.none` or `.sox` link (`--linker-script`).
    linker_script: ?[]const u8 = null,
    /// The entry symbol of the link (`--entry`).
    entry: ?[]const u8 = null,
    /// `sx build` writes the object of the program and does not link
    /// (`--compile-only`).
    compile_only: bool = false,
    /// Library search paths (-L flags).
    lib_paths: []const []const u8 = &.{},
    /// Framework search paths (-F flags). Apple-only.
    framework_paths: []const []const u8 = &.{},
    /// Output path override.
    output_path: ?[]const u8 = null,
    /// Linker command (null = "cc" on Unix, "link.exe" on Windows).
    linker: ?[]const u8 = null,
    /// Sysroot for cross-compilation (passed as --sysroot to linker).
    sysroot: ?[]const u8 = null,
    /// Extra flags passed through to the linker (e.g. Emscripten -s flags).
    extra_link_flags: []const []const u8 = &.{},
    /// Custom WASM shell template path (overrides the built-in template).
    wasm_shell_path: ?[]const u8 = null,
    /// Path to a `.app` bundle directory to produce (iOS/macOS). When set, the
    /// linker output is moved into the bundle alongside a generated Info.plist
    /// and ad-hoc signed for simulator runs.
    bundle_path: ?[]const u8 = null,
    /// CFBundleIdentifier for the bundle (e.g. "co.swipelab.sxhello").
    /// Required when `bundle_path` is set. On Android, doubles as the
    /// AndroidManifest package="..." attribute.
    bundle_id: ?[]const u8 = null,
    /// The app's version and build number, `@BuildOptions.appVersion` and
    /// `buildNumber` when the `@run` configuration leaves them null.
    app_version: ?[]const u8 = null,
    build_number: ?[]const u8 = null,
    /// `@BuildOptions.usesNonExemptEncryption` when the `@run` configuration
    /// leaves it null.
    uses_non_exempt_encryption: ?bool = null,
    /// Path to a `.apk` file to produce (Android). When set, the linked
    /// `.so` is wrapped into a debug-signed APK ready for `adb install`.
    apk_path: ?[]const u8 = null,
    /// Custom AndroidManifest.xml path. When null, a minimal NativeActivity
    /// manifest is generated from `bundle_id`.
    manifest_path: ?[]const u8 = null,
    /// Debug keystore for APK signing. Defaults to `~/.android/debug.keystore`.
    keystore_path: ?[]const u8 = null,
    /// Codesigning identity (e.g. `"Apple Development: Alex (TEAMID)"` or a
    /// SHA-1 fingerprint from `security find-identity -p codesigning`).
    /// When null, ad-hoc signs with `-` (sufficient for simulator, not device).
    codesign_identity: ?[]const u8 = null,
    /// Path to a `.mobileprovision` to embed as `embedded.mobileprovision`.
    /// Required for real-device builds.
    provisioning_profile: ?[]const u8 = null,
    /// Path to an entitlements plist. When null and `provisioning_profile`
    /// is set, the entitlements are auto-extracted from the profile.
    entitlements_path: ?[]const u8 = null,
    /// True when emitting an ahead-of-time binary (`sx build`), false for
    /// in-process JIT (`sx run`). Used by emit_llvm to gate code that only
    /// makes sense for a standalone executable — e.g. the macOS bundle
    /// `chdir` shouldn't run in JIT mode because it would mutate the host
    /// sx process's CWD.
    is_aot: bool = false,
    /// True when compiling a test binary (`sx test`). Exposes `@host.isTest == true`,
    /// activates `@test(...)` blocks in targeted files, and hands the entry
    /// point to the stdlib test runner instead of any user `main`.
    is_test: bool = false,
    /// Keep the DWARF-bearing object file after linking (`--emit-obj`) so a
    /// debugger can step the binary: macOS resolves via the debug map → the
    /// `.o`; Linux carries DWARF in the binary directly. Implies `-O0` unless
    /// `--opt` is given explicitly (DWARF is only emitted at opt none/less).
    /// The object is kept beside the binary as `<output>.o`, the link-time
    /// path its debug map resolves to.
    emit_obj: bool = false,
    /// Self-contained link backend (bundled `zig cc`). `.auto` uses it when a
    /// `zig` is discoverable, the target is Linux, and no explicit `--linker`
    /// was given; `.on` forces it (error if no zig / non-Linux target); `.off`
    /// uses the system `cc`. See design/bundled-zig-link-backend-design.md.
    self_contained: SelfContained = .auto,

    pub const SelfContained = enum { auto, on, off };

    pub const CodeModel = enum {
        default,
        tiny,
        small,
        kernel,
        large,

        pub fn toLLVM(self: CodeModel) c.LLVMCodeModel {
            return switch (self) {
                .default => c.LLVMCodeModelDefault,
                .tiny => c.LLVMCodeModelTiny,
                .small => c.LLVMCodeModelSmall,
                .kernel => c.LLVMCodeModelKernel,
                .large => c.LLVMCodeModelLarge,
            };
        }
    };

    pub const RelocModel = enum {
        static,
        pic,

        pub fn toLLVM(self: RelocModel) c.LLVMRelocMode {
            return switch (self) {
                .static => c.LLVMRelocStatic,
                .pic => c.LLVMRelocPIC,
            };
        }
    };

    /// True when LLVM compiles the target with `code_model`. LLVM stops the
    /// process on a model that the target does not have: AArch64 has no kernel
    /// model and has the tiny model on ELF alone, and x86-64 has no tiny model.
    /// On AArch64 ELF, LLVM gives the code of the small model for the large
    /// model with PIC.
    pub fn takesCodeModel(self: TargetConfig) bool {
        if (self.isAarch64()) {
            const elf = !self.isMacOS() and !self.isIOS() and !self.isWindows() and !self.isUefi();
            return switch (self.code_model) {
                .kernel => false,
                .tiny => elf,
                .large => !elf or self.reloc_model == .static,
                else => true,
            };
        }
        if (self.isX86_64()) return self.code_model != .tiny;
        return true;
    }

    /// The flags that give `@import c` sources the codegen of the sx code:
    /// the relocation model, the code model, `--no-builtins`, no red zone on
    /// an x86-64 `.none` kernel, and no stack probe on a UEFI target, whose
    /// image has no `__chkstk` to call.
    pub fn cCodegenFlags(self: TargetConfig, out: *std.ArrayList([:0]const u8), allocator: std.mem.Allocator) !void {
        if (self.reloc_model == .static) try out.append(allocator, "-fno-pic");
        if (self.code_model != .default) try out.append(allocator, switch (self.code_model) {
            .default => unreachable,
            .tiny => "-mcmodel=tiny",
            .small => "-mcmodel=small",
            .kernel => "-mcmodel=kernel",
            .large => "-mcmodel=large",
        });
        if (self.no_builtins) try out.append(allocator, "-fno-builtin");
        if (self.hasNoRedZone()) try out.append(allocator, "-mno-red-zone");
        if (self.isUefi()) try out.append(allocator, "-mno-stack-arg-probe");
    }

    /// An x86-64 `.none` kernel keeps no data below the stack pointer: an
    /// interrupt writes its frame there.
    pub fn hasNoRedZone(self: TargetConfig) bool {
        return self.isX86_64() and self.isNone();
    }

    pub const OptLevel = enum {
        none,
        less,
        default,
        aggressive,

        pub fn toLLVM(self: OptLevel) c.LLVMCodeGenOptLevel {
            return switch (self) {
                .none => c.LLVMCodeGenLevelNone,
                .less => c.LLVMCodeGenLevelLess,
                .default => c.LLVMCodeGenLevelDefault,
                .aggressive => c.LLVMCodeGenLevelAggressive,
            };
        }

        /// LLVM's middle-end optimization pipeline. The target-machine codegen
        /// level above only tunes instruction selection; non-O0 builds also need
        /// a PassBuilder pipeline for inlining, scalar simplification, vectorization,
        /// dead-code elimination, and the other language-independent IR passes.
        pub fn toLLVMPassPipeline(self: OptLevel) ?[:0]const u8 {
            return switch (self) {
                .none => null,
                .less => "default<O1>",
                .default => "default<O2>",
                .aggressive => "default<O3>",
            };
        }

        /// Keep C sources brought in through `@import c` at the same optimization
        /// level as the sx translation unit.
        pub fn toClangFlag(self: OptLevel) [:0]const u8 {
            return switch (self) {
                .none => "-O0",
                .less => "-O1",
                .default => "-O2",
                .aggressive => "-O3",
            };
        }
    };

    /// Check if target triple indicates aarch64/arm64 (runtime check, not comptime).
    pub fn isAarch64(self: TargetConfig) bool {
        return self.tripleHasPrefix("aarch64", "arm64");
    }

    /// Check if target triple indicates x86_64/x86-64.
    pub fn isX86_64(self: TargetConfig) bool {
        return self.tripleHasPrefix("x86_64", "x86-64");
    }

    /// Check if target triple indicates Windows (contains "windows" or "win32").
    pub fn isWindows(self: TargetConfig) bool {
        return self.tripleContains("windows") or self.tripleContains("win32");
    }

    /// Check if target triple indicates WebAssembly (wasm32 or wasm64).
    pub fn isWasm(self: TargetConfig) bool {
        return self.tripleHasPrefix("wasm32", "wasm64");
    }

    /// Check if target triple indicates wasm32 specifically (4-byte pointers, i32 size_t).
    pub fn isWasm32(self: TargetConfig) bool {
        return self.tripleHasPrefix("wasm32", "wasm32");
    }

    /// Check if target triple indicates wasm64 specifically (8-byte pointers, i64 size_t).
    pub fn isWasm64(self: TargetConfig) bool {
        return self.tripleHasPrefix("wasm64", "wasm64");
    }

    /// Check if target triple indicates macOS/Darwin (does not match iOS).
    pub fn isMacOS(self: TargetConfig) bool {
        if (self.isIOS()) return false;
        return self.tripleContains("darwin") or self.tripleContains("macos");
    }

    /// Check if target triple indicates iOS (device or simulator).
    pub fn isIOS(self: TargetConfig) bool {
        return self.tripleContains("-apple-ios");
    }

    /// Check if target triple indicates the iOS Simulator.
    pub fn isIOSSimulator(self: TargetConfig) bool {
        return self.isIOS() and self.tripleContains("simulator");
    }

    /// Check if target triple indicates a real iOS device (not Simulator).
    pub fn isIOSDevice(self: TargetConfig) bool {
        return self.isIOS() and !self.tripleContains("simulator");
    }

    /// The largest alignment that the storage of a global gets from the
    /// linker and the loader, or null where they keep each alignment that an
    /// object asks for. The Apple linker caps a section at the alignment of
    /// its segment, the page of the arch, and the kernel slides an image by
    /// pages.
    pub fn globalAlignLimit(self: TargetConfig) ?u32 {
        if (!self.isMacOS() and !self.isIOS()) return null;
        return if (self.isAarch64()) 16384 else 4096;
    }

    /// Check if target triple indicates Linux (NOT Android — Android uses
    /// "linux-android" too but isAndroid() must take precedence).
    pub fn isLinux(self: TargetConfig) bool {
        if (self.isAndroid()) return false;
        return self.tripleContains("linux");
    }

    /// Check if target triple indicates Android (e.g. aarch64-linux-android21).
    pub fn isAndroid(self: TargetConfig) bool {
        return self.tripleContains("android");
    }

    /// Check if target triple indicates Emscripten (contains "emscripten").
    pub fn isEmscripten(self: TargetConfig) bool {
        return self.tripleContains("emscripten");
    }

    /// True for a bare-metal target that is not sox: a triple that names no
    /// hosted OS and has a `none` component (`aarch64-unknown-none-elf`,
    /// `arm-none-eabi`). `aarch64-macos-none` is macOS, and `x86_64-none-uefi`
    /// is UEFI.
    pub fn isNone(self: TargetConfig) bool {
        if (self.sox or self.isUefi()) return false;
        if (self.isWasm() or self.isWindows() or self.isAndroid() or self.isLinux() or self.isIOS() or self.isMacOS()) return false;
        var parts = std.mem.splitScalar(u8, self.effectiveTriple(), '-');
        _ = parts.next();
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, "none")) return true;
        }
        return false;
    }

    /// True for an EL0 program on sox.
    pub fn isSox(self: TargetConfig) bool {
        return self.sox;
    }

    /// True for a UEFI application (`x86_64-unknown-uefi`): a PE32+ image
    /// that the firmware loads, with the Microsoft x64 convention.
    pub fn isUefi(self: TargetConfig) bool {
        return self.tripleContains("-uefi");
    }

    /// True for a target with no C library: `.none`, `.sox` and `.uefi`.
    pub fn isFreestanding(self: TargetConfig) bool {
        return self.isNone() or self.isSox() or self.isUefi();
    }

    /// True when the C convention of the target is the Microsoft x64
    /// convention: an x86-64 Windows or UEFI target.
    pub fn isWin64(self: TargetConfig) bool {
        return self.isX86_64() and (self.isWindows() or self.isUefi());
    }

    /// How many pointer-sized words the target's C `va_list` occupies.
    ///
    /// x86-64 SysV holds a three-word register-save record; AArch64 AAPCS holds
    /// a four-word one. Windows and Apple's AArch64 pass the tail on the stack,
    /// so a list there is one pointer, as it is on wasm. A count above one is
    /// the COMPOSITE shape: the C parameter points at the record. A count of
    /// one is the POINTER-LIKE shape: the C parameter IS the word.
    pub fn vaListWords(self: TargetConfig) u8 {
        if (self.isWindows() or self.isUefi()) return 1;
        if (self.isX86_64()) return 3;
        if (self.isAarch64() and !self.isMacOS() and !self.isIOS()) return 4;
        return 1;
    }

    fn effectiveTriple(self: TargetConfig) []const u8 {
        if (self.triple) |t| return std.mem.span(t);
        return defaultTargetTriple();
    }

    fn tripleHasPrefix(self: TargetConfig, prefix1: []const u8, prefix2: []const u8) bool {
        const span = self.effectiveTriple();
        return std.mem.startsWith(u8, span, prefix1) or std.mem.startsWith(u8, span, prefix2);
    }

    fn tripleContains(self: TargetConfig, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.effectiveTriple(), needle) != null;
    }

    /// Replaces `--cpu native` with the LLVM name and the features of the host
    /// CPU, followed by the `--features` list, which wins. A host that gives no
    /// features (Apple Silicon) leaves the `--features` list alone. `native`
    /// with a target of another architecture is
    /// `error.NativeCpuForeignArch`, an empty name is `error.EmptyCpu`, and a
    /// name that the LLVM target of the triple does not know is
    /// `error.UnknownCpu`.
    pub fn resolveCpu(self: *TargetConfig, allocator: std.mem.Allocator) !void {
        const cpu = std.mem.span(self.cpu orelse return);
        if (std.mem.eql(u8, cpu, "native")) {
            const host_arch = switch (builtin.cpu.arch) {
                .aarch64 => self.isAarch64(),
                .x86_64 => self.isX86_64(),
                else => self.triple == null,
            };
            if (!host_arch) return error.NativeCpuForeignArch;
            const name = c.LLVMGetHostCPUName();
            defer c.LLVMDisposeMessage(name);
            const features = c.LLVMGetHostCPUFeatures();
            defer c.LLVMDisposeMessage(features);
            self.cpu = (try allocator.dupeZ(u8, std.mem.span(name))).ptr;
            const host_features = std.mem.span(features);
            if (host_features.len > 0) {
                self.features = if (self.features) |given|
                    (try std.fmt.allocPrintSentinel(allocator, "{s},{s}", .{ host_features, std.mem.span(given) }, 0)).ptr
                else
                    (try allocator.dupeZ(u8, host_features)).ptr;
            }
        }
        if (std.mem.span(self.cpu.?).len == 0) return error.EmptyCpu;
        if (c.sx_llvm_cpu_is_valid(self.triple, self.cpu.?) == 0) return error.UnknownCpu;
    }

    /// The LLVM CPU of the target: the `--cpu` name, else `apple-m1` on
    /// macOS `aarch64` (every Mac of that architecture has at least its
    /// features) and `generic` on the other targets.
    pub fn getCpu(self: TargetConfig) [*:0]const u8 {
        if (self.cpu) |cpu| return cpu;
        if (self.isMacOS() and self.isAarch64()) return "apple-m1";
        return "generic";
    }

    /// True when the baseline subtarget (`getCpu`, `getFeatures`) enables the
    /// LLVM feature `feature`, false when it does not, and null when the LLVM
    /// target of the triple does not know the feature.
    pub fn baselineHasFeature(self: TargetConfig, feature: [*:0]const u8) ?bool {
        var out: [1]?bool = undefined;
        const names = [1][*:0]const u8{feature};
        self.baselineHasFeatures(&names, &out);
        return out[0];
    }

    /// `out[i]` tells whether the baseline subtarget enables `names[i]`. It
    /// is null when the target does not know the feature or the triple has no
    /// LLVM target.
    pub fn baselineHasFeatures(self: TargetConfig, names: []const [*:0]const u8, out: []?bool) void {
        std.debug.assert(names.len == out.len);
        var states: [64]c.SxFeatureState = undefined;
        var done: usize = 0;
        while (done < names.len) {
            const n = @min(states.len, names.len - done);
            if (c.sx_llvm_subtarget_has_features(self.triple, self.getCpu(), self.getFeatures(), @ptrCast(names[done..].ptr), @intCast(n), &states) == 0) {
                @memset(out, null);
                return;
            }
            for (states[0..n], out[done..][0..n]) |state, *o| o.* = switch (state) {
                c.SX_FEATURE_ENABLED => true,
                c.SX_FEATURE_DISABLED => false,
                else => null,
            };
            done += n;
        }
    }

    /// On x86-64, the bytes of the widest vector register that the baseline
    /// CPU has: 64 with AVX-512F, 32 with AVX, 16 otherwise. Null on other
    /// targets.
    pub fn baselineVectorBytes(self: TargetConfig) ?u64 {
        if (!self.isX86_64()) return null;
        if (self.baselineHasFeature("avx512f") orelse false) return 64;
        if (self.baselineHasFeature("avx") orelse false) return 32;
        return 16;
    }

    pub fn getFeatures(self: TargetConfig) [*:0]const u8 {
        return self.features orelse "";
    }

    pub fn getLinker(self: TargetConfig) []const u8 {
        return self.linker orelse "cc";
    }

    /// Sets the `--sysroot`. A path that names no directory is
    /// `error.SysrootNotDirectory`: GCC, and a clang that finds GCC beside its
    /// own binary, take the C runtime from their install directory and link
    /// without the sysroot.
    pub fn setSysroot(self: *TargetConfig, io: std.Io, path: []const u8) error{SysrootNotDirectory}!void {
        var dir = std.Io.Dir.openDir(.cwd(), io, path, .{}) catch return error.SysrootNotDirectory;
        dir.close(io);
        self.sysroot = path;
    }

    /// True when this target is in scope for the bundled-`zig` backend:
    /// the three desktop OSes (macOS, Linux, Windows). iOS/Android/wasm keep
    /// their specialized toolchains.
    pub fn zigBackendInScope(self: TargetConfig) bool {
        return self.isMacOS() or self.isLinux() or self.isWindows();
    }

    /// The zig `-target` for the bundled-zig link backend. sx triples already
    /// use zig's scheme, so this is pure pass-through; only the null
    /// (host-default) case synthesizes a portable triple from the host arch +
    /// host OS (musl on Linux for static portability, mingw on Windows).
    /// Caller owns the returned slice.
    pub fn zigTargetTriple(self: TargetConfig, allocator: std.mem.Allocator) ![]const u8 {
        return self.zigTargetTripleFor(allocator, builtin.os.tag);
    }

    /// `zigTargetTriple` against an explicit host OS: only the null-triple
    /// (host-default) case consults it. Caller owns the returned slice.
    pub fn zigTargetTripleFor(self: TargetConfig, allocator: std.mem.Allocator, host_os: std.Target.Os.Tag) ![]const u8 {
        if (self.triple) |t| return allocator.dupe(u8, std.mem.span(t));
        const arch: []const u8 = if (self.isAarch64()) "aarch64" else "x86_64";
        const os_abi: []const u8 = switch (host_os) {
            .linux => "linux-musl",
            .macos => "macos-none",
            .windows => "windows-gnu",
            else => "linux-musl",
        };
        return std.fmt.allocPrint(allocator, "{s}-{s}", .{ arch, os_abi });
    }
};

/// Decide whether the link step drives the bundled-`zig` backend
/// (`zig cc -target …`) or the system linker. Returns the zig path to use,
/// or null for the system linker. Errors loudly when a self-contained link is
/// requested but cannot be satisfied — never silently falls back in that case.
///
/// Auto mode engages ONLY for a *bundled* zig (a real distribution): a
/// PATH-only zig is a dev convenience and never hijacks a native build, so the
/// dev/CI corpus keeps using the system toolchain. `--self-contained` forces
/// the backend with either bundled or PATH zig.
/// See design/bundled-zig-link-backend-design.md §3.5.
fn selectZigLinker(allocator: std.mem.Allocator, tc: TargetConfig) !?[]const u8 {
    switch (tc.self_contained) {
        .off => return null,
        .on => {
            if (!tc.zigBackendInScope()) {
                std.debug.print("error: --self-contained supports macOS/Linux/Windows targets only\n", .{});
                return error.LinkError;
            }
            const found = zig_backend.discoverZig(allocator) orelse {
                std.debug.print("error: --self-contained requested but no usable `zig` was found (set $SX_ZIG or put zig on PATH)\n", .{});
                return error.LinkError;
            };
            return found.path;
        },
        .auto => {
            if (!tc.zigBackendInScope()) return null;
            if (tc.linker != null) return null; // explicit --linker wins
            const found = zig_backend.discoverZig(allocator) orelse return null;
            if (!found.bundled) return null; // PATH zig does not auto-engage
            return found.path;
        },
    }
}

fn hasStaticLinkFlag(flags: []const []const u8) bool {
    for (flags) |flag| {
        var it = std.mem.tokenizeScalar(u8, flag, ' ');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, "-static")) return true;
        }
    }
    return false;
}

/// Build the `zig cc` link argv (shared across macOS/Linux/Windows). zig cc is
/// a clang-compatible driver, so `-o`/`-L`/`-l`/`-framework`/extra objects all
/// pass through. `-static` is added only for musl (the portable Linux path);
/// macOS cannot static-link libSystem and Windows uses dynamic mingw.
fn emitZigLinkArgv(
    argv: *std.ArrayList([]const u8),
    allocator: std.mem.Allocator,
    zig_path: []const u8,
    output_obj: []const u8,
    extra_objects: []const []const u8,
    output_bin: []const u8,
    libraries: []const []const u8,
    frameworks: []const []const u8,
    tc: TargetConfig,
) !void {
    try argv.appendSlice(allocator, &.{ zig_path, "cc" });
    if (tc.isMacOS()) {
        // The object stays Mach-O (emitted from Apple's `apple-darwin` triple,
        // which LLVM needs), but zig's -target parser rejects that scheme — so
        // hand it zig's vendor-less `<arch>-macos`. No -static (libSystem can't
        // be statically linked). Frameworks off a Mac need an SDK (out of scope).
        const arch: []const u8 = if (tc.isAarch64()) "aarch64" else "x86_64";
        try argv.appendSlice(allocator, &.{ "-target", try std.fmt.allocPrint(allocator, "{s}-macos", .{arch}) });
    } else {
        const ztriple = try tc.zigTargetTriple(allocator);
        try argv.appendSlice(allocator, &.{ "-target", ztriple });
        if (std.mem.indexOf(u8, ztriple, "musl") != null) {
            try argv.append(allocator, "-static");
        } else if (tc.isLinux() and !hasStaticLinkFlag(tc.extra_link_flags)) {
            try argv.append(allocator, "-rdynamic");
        }
    }
    try argv.appendSlice(allocator, &.{ output_obj, "-o", output_bin });
    for (extra_objects) |eo| try argv.append(allocator, eo);

    if (tc.sysroot) |sr| {
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "--sysroot={s}", .{sr}));
    }
    for (tc.lib_paths) |lp| {
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "-L{s}", .{lp}));
    }
    for (libraries) |lib| {
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "-l{s}", .{lib}));
    }
    // Frameworks are Apple-only; ignored on Linux/Windows.
    if (tc.isMacOS()) {
        for (frameworks) |fw| {
            try argv.append(allocator, "-framework");
            try argv.append(allocator, fw);
        }
    }
    for (tc.extra_link_flags) |flag| {
        var it = std.mem.tokenizeScalar(u8, flag, ' ');
        while (it.next()) |part| try argv.append(allocator, part);
    }
}

/// Execute a precompiled object file in-process using LLVM's ORC JIT.
/// Takes ownership of obj_buf and of every `c_objects` buffer: the
/// `@import c` objects link into the program's JITDylib, so references
/// resolve in both directions. Their initializers run before main(); when
/// main() returns or the program exits, the atexit handlers run, then their
/// finalizers. Returns the exit code from main().
/// Once the initializers start, the JIT stays loaded for the rest of the
/// process, as a built binary's code does: a thread the program started can
/// outlive main() and still run that code. The caller ends the process.
/// `priority_dylibs` are consulted for symbols BEFORE the process-wide
/// search, in order: dylibs that belong to the program (`@library` deps
/// in declaration order) must win over a same-named export of an image
/// the host process happens to carry (libz via LLVM, libsqlite3 via
/// CoreServices, ...).
pub fn runJITFromObject(obj_buf: c.LLVMMemoryBufferRef, c_objects: []const c.LLVMMemoryBufferRef, priority_dylibs: []const [:0]const u8) !u8 {
    const program = try loadJIT(obj_buf, c_objects, priority_dylibs);

    // Reset host TLS runtime slots before executing JIT code; compilation shares this thread.
    _ = sx_trace_swap(null);
    sx_trace_clear();
    sx_fiber_set_worker(null);
    sx_jni_env_tl_set(null);

    _ = atexit(finalizeJIT);
    unfinalized_jit = .{ .jit = program.jit, .c_lifecycle = program.c_lifecycle };
    const err = c.sx_jit_run_initializers(program.jit, program.c_lifecycle);
    if (err != null) {
        unfinalized_jit = null;
        const msg = c.LLVMGetErrorMessage(err);
        defer c.LLVMDisposeErrorMessage(msg);
        std.debug.print("JIT initializer error: {s}\n", .{std.mem.span(msg)});
        return error.CompileError;
    }

    // The exit code is main's integer return truncated to u8 — matching the
    // OS truncation an AOT binary's exit status already gets, so JIT and AOT
    // agree (e.g. 1105 -> 81, -1 -> 255, 256 -> 0). Bit-cast i32 -> u32 first
    // so negatives wrap as two's-complement low byte rather than being clamped.
    const main_fn: *const fn () callconv(.c) i32 = @ptrFromInt(program.main_addr);
    const result = main_fn();
    finalizeJIT();
    return @truncate(@as(u32, @bitCast(result)));
}

const LoadedJIT = struct {
    jit: c.LLVMOrcLLJITRef,
    c_lifecycle: ?*c.SxJitCLifecycle,
    main_addr: c.LLVMOrcExecutorAddress,
};

/// Links the program into a new JIT and looks up its `main`. No program code
/// runs here, so a failure disposes the JIT.
fn loadJIT(obj_buf: c.LLVMMemoryBufferRef, c_objects: []const c.LLVMMemoryBufferRef, priority_dylibs: []const [:0]const u8) !LoadedJIT {
    // Create LLJIT with default builder (no custom TM needed — .o is precompiled)
    var jit: c.LLVMOrcLLJITRef = null;
    var err = c.LLVMOrcCreateLLJIT(&jit, null);
    if (err != null) {
        const msg = c.LLVMGetErrorMessage(err);
        defer c.LLVMDisposeErrorMessage(msg);
        std.debug.print("JIT error: {s}\n", .{std.mem.span(msg)});
        return error.CompileError;
    }
    errdefer _ = c.LLVMOrcDisposeLLJIT(jit);
    c.sx_jit_prepare_compact_unwind_by_address(jit);

    const jd = c.LLVMOrcLLJITGetMainJITDylib(jit);
    const prefix = c.LLVMOrcLLJITGetGlobalPrefix(jit);

    // Program-owned dylibs first (generators run in attachment order).
    // A failed generator is skipped: resolution degrades to the
    // process-wide search below.
    for (priority_dylibs) |path| {
        var pgen: c.LLVMOrcDefinitionGeneratorRef = null;
        err = c.LLVMOrcCreateDynamicLibrarySearchGeneratorForPath(&pgen, path.ptr, prefix, null, null);
        if (err != null) {
            const msg = c.LLVMGetErrorMessage(err);
            defer c.LLVMDisposeErrorMessage(msg);
            std.debug.print("warning: JIT could not search '{s}': {s}\n", .{ path, std.mem.span(msg) });
            continue;
        }
        c.LLVMOrcJITDylibAddGenerator(jd, pgen);
    }

    // Process-wide fallback so the JIT finds libc (printf, etc.)
    var gen: c.LLVMOrcDefinitionGeneratorRef = null;
    err = c.LLVMOrcCreateDynamicLibrarySearchGeneratorForProcess(&gen, prefix, null, null);
    if (err != null) {
        const msg = c.LLVMGetErrorMessage(err);
        defer c.LLVMDisposeErrorMessage(msg);
        std.debug.print("JIT symbol gen error: {s}\n", .{std.mem.span(msg)});
        return error.CompileError;
    }
    c.LLVMOrcJITDylibAddGenerator(jd, gen);

    jit_emutls.init();
    var emutls = c.LLVMOrcCSymbolMapPair{
        .Name = c.LLVMOrcLLJITMangleAndIntern(jit, "__emutls_get_address"),
        .Sym = .{
            .Address = @intFromPtr(&jit_emutls.getAddress),
            .Flags = .{ .GenericFlags = c.LLVMJITSymbolGenericFlagsExported | c.LLVMJITSymbolGenericFlagsCallable, .TargetFlags = 0 },
        },
    };
    const emutls_mu = c.LLVMOrcAbsoluteSymbols(&emutls, 1);
    err = c.LLVMOrcJITDylibDefine(jd, emutls_mu);
    if (err != null) {
        c.LLVMOrcDisposeMaterializationUnit(emutls_mu);
        const msg = c.LLVMGetErrorMessage(err);
        defer c.LLVMDisposeErrorMessage(msg);
        std.debug.print("JIT define error: {s}\n", .{std.mem.span(msg)});
        return error.CompileError;
    }

    var c_lifecycle: ?*c.SxJitCLifecycle = null;
    if (c_objects.len > 0) {
        err = c.sx_jit_add_c_objects(jit, c_objects.ptr, c_objects.len, &c_lifecycle);
        if (err != null) {
            const msg = c.LLVMGetErrorMessage(err);
            defer c.LLVMDisposeErrorMessage(msg);
            std.debug.print("JIT add object error: {s}\n", .{std.mem.span(msg)});
            return error.CompileError;
        }
    }
    err = c.LLVMOrcLLJITAddObjectFile(jit, jd, obj_buf);
    if (err != null) {
        const msg = c.LLVMGetErrorMessage(err);
        defer c.LLVMDisposeErrorMessage(msg);
        std.debug.print("JIT add object error: {s}\n", .{std.mem.span(msg)});
        return error.CompileError;
    }

    // Look up the "main" function
    var main_addr: c.LLVMOrcExecutorAddress = 0;
    err = c.LLVMOrcLLJITLookup(jit, &main_addr, "main");
    if (err != null) {
        const msg = c.LLVMGetErrorMessage(err);
        defer c.LLVMDisposeErrorMessage(msg);
        std.debug.print("JIT lookup error: {s}\n", .{std.mem.span(msg)});
        return error.CompileError;
    }

    // ORC can report success from the `main` lookup while leaving `main_addr`
    // at 0 — calling @ptrFromInt(0) then segfaults. The pre-JIT entry-point
    // check in main.zig rejects a program with no `main` (and catches the
    // NON-zero garbage address too); this guard keeps a null entry from being
    // called on any path that reaches here.
    if (main_addr == 0) {
        std.debug.print("error: no 'main' function found in JIT module\n", .{});
        return error.CompileError;
    }

    return .{ .jit = jit, .c_lifecycle = c_lifecycle, .main_addr = main_addr };
}

extern "c" fn atexit(func: *const fn () callconv(.c) void) c_int;
extern fn sx_trace_swap(ring: ?*anyopaque) ?*anyopaque;
extern fn sx_trace_clear() void;
extern fn sx_fiber_set_worker(w: ?*anyopaque) void;
extern fn sx_jni_env_tl_set(env: ?*anyopaque) void;

/// The JIT whose finalizers are still owed. A program that calls exit()
/// never returns from main(), so `finalizeJIT` also runs as an atexit handler.
var unfinalized_jit: ?struct { jit: c.LLVMOrcLLJITRef, c_lifecycle: ?*c.SxJitCLifecycle } = null;

fn finalizeJIT() callconv(.c) void {
    const pending = unfinalized_jit orelse return;
    unfinalized_jit = null;
    const err = c.sx_jit_run_finalizers(pending.jit, pending.c_lifecycle);
    if (err != null) {
        const msg = c.LLVMGetErrorMessage(err);
        defer c.LLVMDisposeErrorMessage(msg);
        std.debug.print("JIT finalizer error: {s}\n", .{std.mem.span(msg)});
    }
}

// Android APK bundling (createApk, compileJniClassSources,
// buildAndroidManifest, ensureDebugKeystore,
// libNameFromSoBasename + helpers) lives in
// `library/modules/platform/bundle.sx`. `src/main.zig` invokes it
// post-link via the BuildOptions callback registered from sx code.
// `--apk <path>` on the CLI is a transitional alias that feeds
// `bundle_path` so the auto-fallback to `platform.bundle.bundleMain`
// fires; programs that opt in via `@onBuild` reach the
// sx bundler directly.

/// Discover the Android NDK root. Honors $ANDROID_NDK_HOME / $ANDROID_NDK_ROOT,
/// otherwise picks the highest-versioned NDK under $HOME/Library/Android/sdk/ndk
/// (the SDK Manager default install location on macOS). Caller owns the slice.
pub fn discoverAndroidNdk(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    if (std.c.getenv("ANDROID_NDK_HOME")) |env| {
        return try allocator.dupe(u8, std.mem.span(env));
    }
    if (std.c.getenv("ANDROID_NDK_ROOT")) |env| {
        return try allocator.dupe(u8, std.mem.span(env));
    }
    const home_env = std.c.getenv("HOME") orelse {
        std.debug.print("error: cannot locate Android NDK \u{2014} set $ANDROID_NDK_HOME\n", .{});
        return error.NdkNotFound;
    };
    const home = std.mem.span(home_env);
    const ndk_root = try std.fmt.allocPrint(allocator, "{s}/Library/Android/sdk/ndk", .{home});
    var dir = std.Io.Dir.openDir(.cwd(), io, ndk_root, .{ .iterate = true }) catch {
        std.debug.print("error: no NDK at {s} \u{2014} install via Android Studio or set $ANDROID_NDK_HOME\n", .{ndk_root});
        return error.NdkNotFound;
    };
    defer dir.close(io);
    var best: ?[]const u8 = null;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (best == null or std.mem.order(u8, entry.name, best.?) == .gt) {
            best = try allocator.dupe(u8, entry.name);
        }
    }
    const version = best orelse {
        std.debug.print("error: no NDK versions under {s}\n", .{ndk_root});
        return error.NdkNotFound;
    };
    return try std.fmt.allocPrint(allocator, "{s}/{s}", .{ ndk_root, version });
}

/// Run `xcrun --sdk <sdk_name> --show-sdk-path` and return the trimmed path.
/// Caller owns the returned slice.
pub fn discoverAppleSdk(allocator: std.mem.Allocator, io: std.Io, sdk_name: []const u8) ![]const u8 {
    const r = std.process.run(allocator, io, .{
        .argv = &.{ "xcrun", "--sdk", sdk_name, "--show-sdk-path" },
    }) catch |e| {
        std.debug.print("error: failed to run xcrun: {} \u{2014} install Xcode Command Line Tools (xcode-select --install)\n", .{e});
        return error.SdkNotFound;
    };
    defer allocator.free(r.stderr);
    errdefer allocator.free(r.stdout);
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("error: xcrun --sdk {s} --show-sdk-path failed\n", .{sdk_name});
        allocator.free(r.stdout);
        return error.SdkNotFound;
    }
    const trimmed = std.mem.trimEnd(u8, r.stdout, " \t\r\n");
    const out = try allocator.dupe(u8, trimmed);
    allocator.free(r.stdout);
    return out;
}

/// Run `<zig> env` and extract its `.lib_dir` (the `lib/zig` root that holds
/// the bundled libc headers + clang builtins). Caller owns the returned slice.
/// Errors loudly — a Linux self-contained build that reached here already
/// needs zig for the link, so a missing/garbled `zig env` is a hard failure,
/// never a silent fallback.
fn zigLibDir(allocator: std.mem.Allocator, io: std.Io, zig_path: []const u8) ![]const u8 {
    const r = std.process.run(allocator, io, .{
        .argv = &.{ zig_path, "env" },
    }) catch |e| {
        std.debug.print("error: failed to run `{s} env`: {}\n", .{ zig_path, e });
        return error.LinkError;
    };
    defer allocator.free(r.stdout);
    defer allocator.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("error: `{s} env` failed\n", .{zig_path});
        return error.LinkError;
    }
    // `zig env` emits ZON: `.{ .zig_exe = "...", .lib_dir = "...", ... }`.
    // Scan for the `.lib_dir = "` key and take the quoted value verbatim.
    const key = ".lib_dir = \"";
    const idx = std.mem.indexOf(u8, r.stdout, key) orelse {
        std.debug.print("error: could not find lib_dir in `{s} env` output\n", .{zig_path});
        return error.LinkError;
    };
    const rest = r.stdout[idx + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse {
        std.debug.print("error: malformed lib_dir in `{s} env` output\n", .{zig_path});
        return error.LinkError;
    };
    return allocator.dupe(u8, rest[0..end]);
}

/// The `libc/include` header set zig carries for a link triple.
pub const LibcHeaderLayout = union(enum) {
    linux: LinuxLibcLayout,
    /// `any-darwin-any`, one set for every arch.
    darwin,
};

pub const LinuxLibcLayout = struct {
    full_arch: []const u8,
    family_arch: []const u8,
    /// `<arch>-linux-<abi_suffix>`.
    abi_suffix: []const u8,
    /// The arch-independent libc dir holding string.h/stdio.h/….
    generic: []const u8,
};

/// The libc header set a link triple needs, or null when zig carries none for
/// it — Windows/wasm, and Android (whose bionic headers come from the NDK
/// sysroot instead).
///
/// Linux ABI selection mirrors zig: a triple containing "gnu" picks glibc,
/// everything else (musl or an unspecified abi, e.g. bare `aarch64-linux`)
/// picks musl — matching zig's default-to-musl for Linux.
pub fn libcHeaderLayout(link_triple: []const u8) !?LibcHeaderLayout {
    if (std.mem.indexOf(u8, link_triple, "darwin") != null or
        std.mem.indexOf(u8, link_triple, "macos") != null) return .darwin;
    if (std.mem.indexOf(u8, link_triple, "linux") == null) return null;
    if (std.mem.indexOf(u8, link_triple, "android") != null) return null;

    const is_aarch64 = std.mem.startsWith(u8, link_triple, "aarch64") or
        std.mem.startsWith(u8, link_triple, "arm64");
    const is_x86_64 = std.mem.startsWith(u8, link_triple, "x86_64") or
        std.mem.startsWith(u8, link_triple, "x86-64");
    if (!is_aarch64 and !is_x86_64) {
        std.debug.print("error: unsupported Linux arch in link target '{s}' (only aarch64 and x86_64 are wired for @import c)\n", .{link_triple});
        return error.LinkError;
    }

    const is_gnu = std.mem.indexOf(u8, link_triple, "gnu") != null;
    return .{ .linux = .{
        .full_arch = if (is_aarch64) "aarch64" else "x86_64",
        .family_arch = if (is_aarch64) "aarch64" else "x86",
        .abi_suffix = if (is_gnu) "gnu" else "musl",
        .generic = if (is_gnu) "generic-glibc" else "generic-musl",
    } };
}

pub const LibcHeaderTarget = struct {
    /// The effective link triple. The C compile targets it too.
    triple: []const u8,
    layout: LibcHeaderLayout,
};

/// The zig libc header set a build's `@import c` units compile against, or
/// null when the target takes its headers elsewhere: Windows/wasm/Android,
/// and macOS on a Mac host or with a `--sysroot`, where the SDK serves them.
///
/// Reads the effective link triple, never `tc.triple` — that is null for a
/// native build, which the zig backend still links as a synthesized triple.
/// Headers must match the libc the link resolves: glibc's LFS redirects
/// reference `open64`/`stat64`/…, which musl does not define. Caller owns
/// `triple`.
pub fn libcHeaderTarget(tc: TargetConfig, allocator: std.mem.Allocator, host_os: std.Target.Os.Tag) !?LibcHeaderTarget {
    const link_triple = try tc.zigTargetTripleFor(allocator, host_os);
    errdefer allocator.free(link_triple);
    const layout = (try libcHeaderLayout(link_triple)) orelse {
        allocator.free(link_triple);
        return null;
    };
    if (layout == .darwin and (host_os == .macos or tc.sysroot != null)) {
        allocator.free(link_triple);
        return null;
    }
    return .{ .triple = link_triple, .layout = layout };
}

pub const LibcHeaders = struct {
    /// The link target these headers belong to; the C compile targets it too.
    triple: []const u8,
    dirs: []const []const u8,
    /// The libc++ and libc++abi header dirs of the same zig, for a C++ source.
    cxx_dirs: []const []const u8,
    /// The libc++ configuration macros (`NAME` or `NAME=VALUE`) of `zig c++`.
    cxx_defines: []const []const u8,
};

/// The macros that `zig c++` defines for its libc++ headers: zig ships them no
/// `__config_site`. The hardening mode is `NONE` because any other mode calls
/// `std::__libcpp_verbose_abort` of the libc++ runtime, which the link does not
/// add.
pub fn libcxxDefines(layout: LibcHeaderLayout) []const []const u8 {
    const common = [_][]const u8{
        "_LIBCPP_ABI_VERSION=1",
        "_LIBCPP_ABI_NAMESPACE=__1",
        "_LIBCPP_HAS_THREADS=1",
        "_LIBCPP_HAS_MONOTONIC_CLOCK",
        "_LIBCPP_HAS_TERMINAL",
        "_LIBCXXABI_DISABLE_VISIBILITY_ANNOTATIONS",
        "_LIBCPP_DISABLE_VISIBILITY_ANNOTATIONS",
        "_LIBCPP_HAS_VENDOR_AVAILABILITY_ANNOTATIONS=0",
        "_LIBCPP_HAS_FILESYSTEM=1",
        "_LIBCPP_HAS_RANDOM_DEVICE",
        "_LIBCPP_HAS_LOCALIZATION",
        "_LIBCPP_HAS_UNICODE",
        "_LIBCPP_HAS_WIDE_CHARACTERS",
        "_LIBCPP_HAS_NO_STD_MODULES",
        "_LIBCPP_PSTL_BACKEND_SERIAL",
        "_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_NONE",
    };
    const linux_gnu = common ++ [_][]const u8{ "_LIBCPP_HAS_MUSL_LIBC=0", "_LIBCPP_HAS_TIME_ZONE_DATABASE" };
    const linux_musl = common ++ [_][]const u8{ "_LIBCPP_HAS_MUSL_LIBC=1", "_LIBCPP_HAS_TIME_ZONE_DATABASE" };
    const darwin = common ++ [_][]const u8{"_LIBCPP_HAS_MUSL_LIBC=0"};
    return switch (layout) {
        .linux => |plan| if (std.mem.eql(u8, plan.abi_suffix, "musl")) &linux_musl else &linux_gnu,
        .darwin => &darwin,
    };
}

/// The libc headers a `@import c` unit compiles against, plus the target they
/// belong to. sx's embedded clang carries no target libc headers, so a
/// `@import c` unit (sqlite, mbedTLS, …) needs these to find `string.h` /
/// `stdio.h` at all; the dirs mirror the set `zig cc` searches (Linux:
/// arch-abi, generic-libc, arch-any, any-linux-any; darwin: any-darwin-any)
/// and come from the bundled/discovered zig's `lib/zig/libc/include`. A C++
/// source also takes the libc++ headers of that zig, as `zig c++` does.
///
/// Returns null when the link does not go through the zig backend, or when it
/// does but `libcHeaderTarget` names no zig header set — a system-cc link
/// keeps the embedded clang's own header search (headers and linker then agree
/// on the host libc).
/// Errors loudly when zig or the expected header dirs can't be located.
/// Caller owns `triple`, `dirs`, `cxx_dirs` and each of their elements.
pub fn libcIncludeDirs(allocator: std.mem.Allocator, io: std.Io, tc: TargetConfig) !?LibcHeaders {
    // The bundled-zig headers are correct only when the link goes
    // through the zig backend, so mirror selectZigLinker's decision exactly —
    // otherwise headers and linker could disagree (compile musl, link glibc).
    const found = zig_backend.discoverZig(allocator);
    const use_zig = switch (tc.self_contained) {
        .off => false,
        .on => true,
        .auto => (tc.linker == null) and (if (found) |f| f.bundled else false),
    };
    if (!use_zig) return null;

    const header_target = (try libcHeaderTarget(tc, allocator, builtin.os.tag)) orelse return null;

    const zig_path = (found orelse {
        std.debug.print("error: --self-contained build needs a `zig` for its libc headers (set $SX_ZIG or put zig on PATH)\n", .{});
        return error.LinkError;
    }).path;
    const lib_dir = try zigLibDir(allocator, io, zig_path);

    var dirs = std.ArrayList([]const u8).empty;
    switch (header_target.layout) {
        .linux => |plan| {
            // 1. arch+abi dir (e.g. aarch64-linux-musl)
            try dirs.append(allocator, try resolveArchDir(allocator, io, lib_dir, plan.full_arch, plan.family_arch, plan.abi_suffix, zig_path));
            // 2. generic libc dir — holds string.h/stdio.h/… (must exist)
            try dirs.append(allocator, try requireDir(allocator, io, lib_dir, plan.generic, zig_path));
            // 3. arch+any dir (e.g. x86-linux-any)
            try dirs.append(allocator, try resolveArchDir(allocator, io, lib_dir, plan.full_arch, plan.family_arch, "any", zig_path));
            // 4. any-linux-any — cross-arch Linux fallbacks (must exist)
            try dirs.append(allocator, try requireDir(allocator, io, lib_dir, "any-linux-any", zig_path));
        },
        .darwin => try dirs.append(allocator, try requireDir(allocator, io, lib_dir, "any-darwin-any", zig_path)),
    }
    const cxx_dirs = try allocator.alloc([]const u8, 2);
    cxx_dirs[0] = try requireZigDir(io, try std.fs.path.join(allocator, &.{ lib_dir, "libcxx", "include" }), zig_path);
    cxx_dirs[1] = try requireZigDir(io, try std.fs.path.join(allocator, &.{ lib_dir, "libcxxabi", "include" }), zig_path);
    return .{
        .triple = header_target.triple,
        .dirs = try dirs.toOwnedSlice(allocator),
        .cxx_dirs = cxx_dirs,
        .cxx_defines = libcxxDefines(header_target.layout),
    };
}

/// `<lib_dir>/libc/include/<sub>`, asserting it exists. Caller owns the slice.
fn requireDir(allocator: std.mem.Allocator, io: std.Io, lib_dir: []const u8, sub: []const u8, zig_path: []const u8) ![]const u8 {
    return requireZigDir(io, try std.fs.path.join(allocator, &.{ lib_dir, "libc", "include", sub }), zig_path);
}

/// `dir`, a header dir of the zig at `zig_path`, asserting it exists.
fn requireZigDir(io: std.Io, dir: []const u8, zig_path: []const u8) ![]const u8 {
    std.Io.Dir.access(.cwd(), io, dir, .{}) catch {
        std.debug.print("error: expected headers at '{s}' (from zig at '{s}') but the directory is missing\n", .{ dir, zig_path });
        return error.LinkError;
    };
    return dir;
}

/// Resolve `<arch>-linux-<suffix>`, preferring the full arch spelling
/// (`x86_64-linux-musl`) and falling back to the family spelling
/// (`x86-linux-gnu`, `x86-linux-any`) — matching zig's own dir layout.
/// Caller owns the slice.
fn resolveArchDir(allocator: std.mem.Allocator, io: std.Io, lib_dir: []const u8, full_arch: []const u8, family_arch: []const u8, suffix: []const u8, zig_path: []const u8) ![]const u8 {
    const full_sub = try std.fmt.allocPrint(allocator, "{s}-linux-{s}", .{ full_arch, suffix });
    const full = try std.fs.path.join(allocator, &.{ lib_dir, "libc", "include", full_sub });
    if (std.Io.Dir.access(.cwd(), io, full, .{})) |_| return full else |_| {}
    const fam_sub = try std.fmt.allocPrint(allocator, "{s}-linux-{s}", .{ family_arch, suffix });
    const fam = try std.fs.path.join(allocator, &.{ lib_dir, "libc", "include", fam_sub });
    if (std.Io.Dir.access(.cwd(), io, fam, .{})) |_| return fam else |_| {}
    std.debug.print("error: expected libc headers for '{s}'/'{s}' linux-{s} (from zig at '{s}') but neither directory exists\n", .{ full_arch, family_arch, suffix, zig_path });
    return error.LinkError;
}

/// The linker of a `.none` or `.sox` link: the `--linker` command, else the
/// `ld.lld` of a discovered `zig`, else `ld.lld` on the PATH.
fn bareMetalLinker(allocator: std.mem.Allocator, tc: TargetConfig) ![]const []const u8 {
    if (tc.linker) |cmd| return allocator.dupe([]const u8, &.{cmd});
    if (zig_backend.discoverZig(allocator)) |found| return allocator.dupe([]const u8, &.{ found.path, "ld.lld" });
    return &.{"ld.lld"};
}

/// The `ld.lld` argv of a `.none` or `.sox` link: a static ELF with no C
/// library, its segments aligned to 4 KiB pages, the `--linker-script` and
/// the `--entry` symbol when given, then the objects, the libraries and the
/// `--lflags`.
pub fn bareMetalLinkArgv(
    argv: *std.ArrayList([]const u8),
    allocator: std.mem.Allocator,
    linker: []const []const u8,
    output_obj: []const u8,
    extra_objects: []const []const u8,
    output_bin: []const u8,
    libraries: []const []const u8,
    tc: TargetConfig,
) !void {
    try argv.appendSlice(allocator, linker);
    try argv.appendSlice(allocator, &.{ "-static", "--nostdlib", "-z", "max-page-size=4096" });
    if (tc.linker_script) |script| try argv.appendSlice(allocator, &.{ "-T", script });
    if (tc.entry) |symbol| try argv.appendSlice(allocator, &.{ "-e", symbol });
    try argv.append(allocator, output_obj);
    for (extra_objects) |eo| try argv.append(allocator, eo);
    try argv.appendSlice(allocator, &.{ "-o", output_bin });
    for (tc.lib_paths) |lp| {
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "-L{s}", .{lp}));
    }
    for (libraries) |lib| {
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "-l{s}", .{lib}));
    }
    for (tc.extra_link_flags) |flag| {
        var it = std.mem.tokenizeScalar(u8, flag, ' ');
        while (it.next()) |part| try argv.append(allocator, part);
    }
}

/// The linker of a `.uefi` link: the `--linker` command, else the `lld-link`
/// of a discovered `zig`, else `lld-link` on the PATH.
fn uefiLinker(allocator: std.mem.Allocator, tc: TargetConfig) ![]const []const u8 {
    if (tc.linker) |cmd| return allocator.dupe([]const u8, &.{cmd});
    if (zig_backend.discoverZig(allocator)) |found| return allocator.dupe([]const u8, &.{ found.path, "lld-link" });
    return &.{"lld-link"};
}

/// The `lld-link` argv of a `.uefi` link: a PE32+ EFI application with no C
/// library, the `--entry` symbol when given, then the objects, the libraries
/// and the `--lflags`.
pub fn uefiLinkArgv(
    argv: *std.ArrayList([]const u8),
    allocator: std.mem.Allocator,
    linker: []const []const u8,
    output_obj: []const u8,
    extra_objects: []const []const u8,
    output_bin: []const u8,
    libraries: []const []const u8,
    tc: TargetConfig,
) !void {
    try argv.appendSlice(allocator, linker);
    try argv.appendSlice(allocator, &.{ "/subsystem:efi_application", "/nodefaultlib" });
    if (tc.entry) |symbol| try argv.append(allocator, try std.fmt.allocPrint(allocator, "/entry:{s}", .{symbol}));
    try argv.append(allocator, try std.fmt.allocPrint(allocator, "/out:{s}", .{output_bin}));
    try argv.append(allocator, output_obj);
    for (extra_objects) |eo| try argv.append(allocator, eo);
    for (tc.lib_paths) |lp| {
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "/libpath:{s}", .{lp}));
    }
    for (libraries) |lib| {
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "{s}.lib", .{lib}));
    }
    for (tc.extra_link_flags) |flag| {
        var it = std.mem.tokenizeScalar(u8, flag, ' ');
        while (it.next()) |part| try argv.append(allocator, part);
    }
}

/// The NDK `clang` argv of an Android link: a shared library whose segments
/// align to 16 KiB pages, which a 16 KiB-page device (Android 15 on) maps
/// and a 4 KiB-page one maps too. The NativeActivity glue object, when
/// given, keeps its `ANativeActivity_onCreate`. Then the objects, the
/// libraries every Android runtime has, and the `--lflags`.
pub fn androidLinkArgv(
    argv: *std.ArrayList([]const u8),
    allocator: std.mem.Allocator,
    clang: []const u8,
    output_obj: []const u8,
    glue_obj: ?[]const u8,
    extra_objects: []const []const u8,
    output_bin: []const u8,
    tc: TargetConfig,
) !void {
    try argv.append(allocator, clang);
    if (tc.triple) |t| try argv.appendSlice(allocator, &.{ "-target", std.mem.span(t) });
    try argv.appendSlice(allocator, &.{ "-shared", "-fPIC", "-Wl,-z,max-page-size=16384" });
    if (glue_obj != null) try argv.appendSlice(allocator, &.{ "-u", "ANativeActivity_onCreate" });
    try argv.append(allocator, output_obj);
    if (glue_obj) |go| try argv.append(allocator, go);
    for (extra_objects) |eo| try argv.append(allocator, eo);
    try argv.appendSlice(allocator, &.{ "-o", output_bin });
    for (tc.lib_paths) |lp| {
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "-L{s}", .{lp}));
    }
    // `@library` directives mostly name Apple libraries, so an Android link
    // takes only these, and the libraries `opts.addLinkFlag("-l...")` adds.
    try argv.appendSlice(allocator, &.{ "-llog", "-landroid", "-lEGL", "-lGLESv3", "-lm", "-ldl" });
    for (tc.extra_link_flags) |flag| {
        var it = std.mem.tokenizeScalar(u8, flag, ' ');
        while (it.next()) |part| try argv.append(allocator, part);
    }
}

pub fn link(allocator: std.mem.Allocator, io: std.Io, output_obj: []const u8, extra_objects: []const []const u8, output_bin: []const u8, libraries: []const []const u8, frameworks: []const []const u8, target_config: TargetConfig, has_jni_main: bool, tmp_dir: []const u8) !void {
    var argv = std.ArrayList([]const u8).empty;

    const bare_metal = target_config.isNone() or target_config.isSox();
    const uefi = target_config.isUefi();
    const zig_linker = if (bare_metal or uefi) null else try selectZigLinker(allocator, target_config);
    // `link.exe` and `lld-link` take `/entry:`.
    const msvc_link = uefi or (!bare_metal and zig_linker == null and target_config.isWindows());
    if (target_config.linker_script != null and !bare_metal) {
        std.debug.print("error: --linker-script applies to a .none or .sox target alone\n", .{});
        return error.LinkError;
    }
    if (target_config.entry != null and !bare_metal and !msvc_link) {
        std.debug.print("error: --entry applies to a .none, .sox or .uefi target, and to a Windows link through link.exe or lld-link\n", .{});
        return error.LinkError;
    }

    if (bare_metal) {
        try bareMetalLinkArgv(&argv, allocator, try bareMetalLinker(allocator, target_config), output_obj, extra_objects, output_bin, libraries, target_config);
    } else if (uefi) {
        try uefiLinkArgv(&argv, allocator, try uefiLinker(allocator, target_config), output_obj, extra_objects, output_bin, libraries, target_config);
    } else if (zig_linker) |zig_path| {
        // Bundled-zig backend: macOS/Linux/Windows linked uniformly via
        // `zig cc`, which supplies lld + CRT + libc with no host toolchain.
        // `zig cc` keeps each input file open until the link ends, so a link
        // of more objects than the soft open-file limit (256 on macOS by
        // default) fails unless the child inherits a raised limit.
        std.process.raiseFileDescriptorLimit();
        try emitZigLinkArgv(&argv, allocator, zig_path, output_obj, extra_objects, output_bin, libraries, frameworks, target_config);
    } else if (target_config.isIOS()) {
        // iOS: clang driver with -isysroot pointing at the iOS SDK.
        // -l libraries are generally wrong for iOS (Apple ships system code
        // as frameworks); user-declared @library still pass through.
        const linker = target_config.linker orelse "clang";
        try argv.append(allocator, linker);
        if (target_config.triple) |t| {
            try argv.append(allocator, "-target");
            try argv.append(allocator, std.mem.span(t));
        }
        const sdk_path = if (target_config.sysroot) |sr|
            try allocator.dupe(u8, sr)
        else blk: {
            const sdk_name: []const u8 = if (target_config.isIOSSimulator()) "iphonesimulator" else "iphoneos";
            break :blk try discoverAppleSdk(allocator, io, sdk_name);
        };
        try argv.append(allocator, "-isysroot");
        try argv.append(allocator, sdk_path);
        const min_flag: []const u8 = if (target_config.isIOSSimulator()) "-mios-simulator-version-min=15.0" else "-mios-version-min=15.0";
        try argv.append(allocator, min_flag);
        // Embedded framework load path: bundle/Frameworks at runtime.
        try argv.append(allocator, "-Wl,-rpath,@executable_path/Frameworks");
        try argv.append(allocator, output_obj);
        try argv.append(allocator, "-o");
        try argv.append(allocator, output_bin);
        for (extra_objects) |eo| try argv.append(allocator, eo);
        for (target_config.lib_paths) |lp| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "-L{s}", .{lp}));
        }
        for (target_config.framework_paths) |fp| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "-F{s}", .{fp}));
        }
        for (libraries) |lib| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "-l{s}", .{lib}));
        }
        for (frameworks) |fw| {
            try argv.append(allocator, "-framework");
            try argv.append(allocator, fw);
        }
        for (target_config.extra_link_flags) |flag| {
            var it = std.mem.tokenizeScalar(u8, flag, ' ');
            while (it.next()) |part| try argv.append(allocator, part);
        }
    } else if (target_config.isAndroid()) {
        // Android: NDK clang. Produces a shared library (.so).
        //
        // Two entry shapes:
        //
        //   - **main = true path (`has_jni_main = true`)** — the Java side
        //     drives lifecycle (the bundled classes.dex declares an
        //     Activity that overrides `onCreate` etc.). The .so just
        //     provides the JNI implementations, bound by their mangled
        //     `Java_*` export names. No native_app_glue is needed: there's
        //     no `ANativeActivity_onCreate` to host, no `android_main`
        //     event loop to run.
        //
        //   - **Legacy NativeActivity path (`has_jni_main = false`)** —
        //     native_app_glue.c is compiled and linked alongside the sx
        //     code; the glue owns `ANativeActivity_onCreate` and forwards
        //     into the user's `android_main` on a worker thread. The
        //     `-u ANativeActivity_onCreate` keeps the glue's symbol from
        //     being stripped (nothing in our .o references it).
        //
        // The `libraries` parameter (collected from `@library` directives)
        // and `frameworks` parameter (Apple-only by definition) are
        // intentionally ignored here. On Android, users opt into specific
        // libs via `opts.addLinkFlag("-l<name>")` in their build.sx —
        // the platform-specific link surface should be expressed in build
        // options rather than auto-inherited from every imported module
        // (most of which assume Apple targets).
        const ndk_root = if (target_config.sysroot) |sr|
            try allocator.dupe(u8, sr)
        else
            try discoverAndroidNdk(allocator, io);
        const host_tag: []const u8 = if (@import("builtin").os.tag == .macos) "darwin-x86_64" else "linux-x86_64";
        const clang = try std.fmt.allocPrint(allocator, "{s}/toolchains/llvm/prebuilt/{s}/bin/clang", .{ ndk_root, host_tag });

        const glue_obj_opt: ?[]const u8 = if (has_jni_main) null else blk: {
            const glue_src = try std.fmt.allocPrint(allocator, "{s}/sources/android/native_app_glue/android_native_app_glue.c", .{ndk_root});
            const glue_obj = try std.fmt.allocPrint(allocator, "{s}/android_native_app_glue.o", .{tmp_dir});
            var glue_argv = std.ArrayList([]const u8).empty;
            try glue_argv.appendSlice(allocator, &.{ clang, "-c", "-fPIC" });
            if (target_config.triple) |t| {
                try glue_argv.append(allocator, "-target");
                try glue_argv.append(allocator, std.mem.span(t));
            }
            try glue_argv.appendSlice(allocator, &.{ glue_src, "-o", glue_obj });
            const glue_slice = try glue_argv.toOwnedSlice(allocator);
            var glue_child = std.process.spawn(io, .{ .argv = glue_slice }) catch return error.LinkError;
            const glue_term = glue_child.wait(io) catch return error.LinkError;
            if (glue_term != .exited or glue_term.exited != 0) return error.LinkError;
            break :blk glue_obj;
        };

        try androidLinkArgv(&argv, allocator, clang, output_obj, glue_obj_opt, extra_objects, output_bin, target_config);
    } else if (target_config.isEmscripten()) {
        // Emscripten: use emcc as the linker/driver
        const linker = target_config.linker orelse "emcc";
        try argv.appendSlice(allocator, &.{ linker, output_obj, "-o", output_bin });
        for (extra_objects) |eo| try argv.append(allocator, eo);

        if (target_config.sysroot) |sr| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "--sysroot={s}", .{sr}));
        }

        for (target_config.lib_paths) |lp| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "-L{s}", .{lp}));
        }
        // Skip -l flags for Emscripten: libraries like SDL3 are provided via
        // -sUSE_SDL=3, not -lSDL3. User provides everything via --lflags.

        // wasm64: automatically add -sMEMORY64 for the linker
        if (target_config.isWasm64()) {
            try argv.append(allocator, "-sMEMORY64");
        }

        // HTML shell template: use custom path if set, otherwise write built-in template to temp file
        if (std.mem.endsWith(u8, output_bin, ".html")) {
            if (target_config.wasm_shell_path) |custom_shell| {
                try argv.appendSlice(allocator, &.{ "--shell-file", custom_shell });
            } else {
                const shell_html = @embedFile("wasm_shell.html");
                const shell_path = try std.fmt.allocPrint(allocator, "{s}/shell.html", .{tmp_dir});
                std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = shell_path, .data = shell_html }) catch {};
                try argv.appendSlice(allocator, &.{ "--shell-file", shell_path });
            }
        }

        // Extra linker flags (e.g. -sUSE_SDL=3, -sUSE_WEBGL2=1, --preload-file assets)
        // Split space-separated flags into individual argv entries.
        for (target_config.extra_link_flags) |flag| {
            var it = std.mem.tokenizeScalar(u8, flag, ' ');
            while (it.next()) |part| {
                try argv.append(allocator, part);
            }
        }
    } else if (target_config.isWindows()) {
        // Windows: MSVC-style linker flags
        const linker = target_config.linker orelse "link.exe";
        try argv.appendSlice(allocator, &.{ linker, output_obj });
        for (extra_objects) |eo| try argv.append(allocator, eo);
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "/OUT:{s}", .{output_bin}));
        if (target_config.entry) |symbol| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "/entry:{s}", .{symbol}));
        }

        for (target_config.lib_paths) |lp| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "/LIBPATH:{s}", .{lp}));
        }
        for (libraries) |lib| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "{s}.lib", .{lib}));
        }
    } else {
        // Unix: cc-style linker flags
        try argv.append(allocator, target_config.getLinker());
        // The host cc links for the host arch unless told the target's.
        if (target_config.isMacOS() and target_config.triple != null) {
            try argv.appendSlice(allocator, &.{ "-arch", if (target_config.isAarch64()) "arm64" else "x86_64" });
        }
        if (target_config.isLinux() and !hasStaticLinkFlag(target_config.extra_link_flags)) {
            try argv.append(allocator, "-rdynamic");
        }
        try argv.appendSlice(allocator, &.{ output_obj, "-o", output_bin });
        for (extra_objects) |eo| try argv.append(allocator, eo);

        if (target_config.sysroot) |sr| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "--sysroot={s}", .{sr}));
        }

        // User-supplied library paths first
        for (target_config.lib_paths) |lp| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "-L{s}", .{lp}));
        }

        // Auto-detect host OS library paths when linking external libraries
        if (libraries.len > 0 and target_config.triple == null) {
            for (host_lib_paths) |path| {
                try argv.append(allocator, try std.fmt.allocPrint(allocator, "-L{s}", .{path}));
            }
        }

        for (libraries) |lib| {
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "-l{s}", .{lib}));
        }
        // glibc keeps the C99 math functions that the math intrinsics call in libm.
        if (target_config.isLinux()) try argv.append(allocator, "-lm");

        // Frameworks: only meaningful on Apple targets; silently ignored elsewhere.
        if (target_config.isMacOS()) {
            for (frameworks) |fw| {
                try argv.append(allocator, "-framework");
                try argv.append(allocator, fw);
            }
        }

        // Extra linker flags — split space-separated flags into individual argv entries.
        for (target_config.extra_link_flags) |flag| {
            var it = std.mem.tokenizeScalar(u8, flag, ' ');
            while (it.next()) |part| {
                try argv.append(allocator, part);
            }
        }
    }

    const argv_slice = try argv.toOwnedSlice(allocator);
    if (std.c.getenv("SX_DEBUG_LINK") != null) {
        std.debug.print("[sx] link argv:", .{});
        for (argv_slice) |a| std.debug.print(" {s}", .{a});
        std.debug.print("\n", .{});
    }
    var child = std.process.spawn(io, .{
        .argv = argv_slice,
    }) catch return error.LinkError;
    const result = child.wait(io) catch return error.LinkError;
    if (result != .exited) return error.LinkError;
    if (result.exited != 0) return error.LinkError;
}

// Apple .app bundling (createBundle, embedFramework, extractEntitlements,
// buildInfoPlist, codesign) lives in
// `library/modules/platform/bundle.sx`. `src/main.zig` invokes it
// post-link via the BuildOptions callback registered from sx code.

/// After emcc produces HTML output, inject cache-busting hashes into the
/// generated <script> tag and add Module.locateFile for .wasm/.data files.
pub fn postProcessWasmHtml(allocator: std.mem.Allocator, io: std.Io, html_path: []const u8) void {
    const base = if (std.mem.endsWith(u8, html_path, ".html"))
        html_path[0 .. html_path.len - 5]
    else
        return;

    // Hash build output contents (.js + .wasm + optional .data)
    var hash: u64 = 0;
    const exts = [_][]const u8{ ".js", ".wasm", ".data" };
    for (exts) |ext| {
        const path = std.fmt.allocPrint(allocator, "{s}{s}", .{ base, ext }) catch continue;
        if (std.Io.Dir.readFileAlloc(.cwd(), io, path, allocator, .limited(64 * 1024 * 1024))) |data| {
            hash = std.hash.Wyhash.hash(hash, data);
        } else |_| {}
    }

    const hash_hex = std.fmt.allocPrint(allocator, "{x:0>8}", .{@as(u32, @truncate(hash))}) catch return;

    // Read the final HTML produced by emcc
    const html = std.Io.Dir.readFileAlloc(.cwd(), io, html_path, allocator, .limited(10 * 1024 * 1024)) catch return;

    var out = std.ArrayList(u8).empty;
    var pos: usize = 0;
    var search: usize = 0;
    var injected_locateFile = false;

    // Find emcc's generated script tag: <script ...src="*.js"></script>
    // Inject ?v=HASH into the src and prepend a Module.locateFile script.
    while (std.mem.indexOfPos(u8, html, search, "src=\"")) |src_start| {
        const val_start = src_start + 5; // past src="
        const val_end = std.mem.indexOfPos(u8, html, val_start, "\"") orelse break;
        const src_val = html[val_start..val_end];

        if (!std.mem.endsWith(u8, src_val, ".js")) {
            search = val_end + 1;
            continue;
        }

        // Find the opening < of this tag to inject locateFile before it
        const tag_start = if (std.mem.lastIndexOf(u8, html[pos..src_start], "<")) |off| pos + off else src_start;

        // Copy everything up to the tag start
        out.appendSlice(allocator, html[pos..tag_start]) catch return;

        // Inject Module.locateFile once, before the first .js script tag
        if (!injected_locateFile) {
            out.appendSlice(allocator, "<script>Module.locateFile=function(p){return p+'?v=") catch return;
            out.appendSlice(allocator, hash_hex) catch return;
            out.appendSlice(allocator, "'}</script>\n") catch return;
            injected_locateFile = true;
        }

        // Copy tag up to the closing quote of src, inserting ?v=HASH
        out.appendSlice(allocator, html[tag_start..val_end]) catch return;
        out.appendSlice(allocator, "?v=") catch return;
        out.appendSlice(allocator, hash_hex) catch return;

        pos = val_end;
        search = val_end;
    }
    // Copy remaining HTML
    out.appendSlice(allocator, html[pos..]) catch return;

    const final = out.toOwnedSlice(allocator) catch return;
    std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = html_path, .data = final }) catch {};
}

/// Build an Apple Darwin triple for `arch` using the host OS version suffix
/// from `LLVMGetDefaultTargetTriple()`, or `darwin20.0.0` (macOS 11, the first
/// macOS of arm64) off a Darwin host. Without a version, `ld` warns about a
/// missing platform load command and clang reads macOS 10.4, which has no
/// thread-local storage.
pub fn macosTripleForArch(allocator: std.mem.Allocator, arch: []const u8) ![:0]const u8 {
    const span = defaultTargetTriple();
    var it = std.mem.splitScalar(u8, span, '-');
    _ = it.next();
    _ = it.next();
    const os_part = it.next() orelse "";
    const os_suffix = if (std.mem.startsWith(u8, os_part, "darwin")) os_part else "darwin20.0.0";
    return std.fmt.allocPrintSentinel(allocator, "{s}-apple-{s}", .{ arch, os_suffix }, 0);
}

/// Reads the codegen flag at `args[i.*]` into `tc` and moves `i.*` past its
/// value: `--features <list>`, `--code-model <model>`, `--reloc-model <model>`
/// or `--no-builtins`. False when `args[i.*]` is none of them.
pub fn parseCodegenFlag(tc: *TargetConfig, allocator: std.mem.Allocator, args: []const []const u8, i: *usize) !bool {
    const arg = args[i.*];
    if (std.mem.eql(u8, arg, "--no-builtins")) {
        tc.no_builtins = true;
        return true;
    }
    const takes_value = std.mem.eql(u8, arg, "--features") or std.mem.eql(u8, arg, "--code-model") or std.mem.eql(u8, arg, "--reloc-model");
    if (!takes_value) return false;
    i.* += 1;
    if (i.* >= args.len) return error.MissingFlagValue;
    const value = args[i.*];
    if (std.mem.eql(u8, arg, "--features")) {
        tc.features = (try allocator.dupeZ(u8, value)).ptr;
    } else if (std.mem.eql(u8, arg, "--code-model")) {
        tc.code_model = std.meta.stringToEnum(TargetConfig.CodeModel, value) orelse return error.UnknownCodeModel;
    } else {
        tc.reloc_model = std.meta.stringToEnum(TargetConfig.RelocModel, value) orelse return error.UnknownRelocModel;
    }
    return true;
}

/// Sets the target of `tc` from a `--target` value: a shorthand alias or a
/// triple.
pub fn setTarget(tc: *TargetConfig, allocator: std.mem.Allocator, raw: []const u8) !void {
    tc.triple = (try expandTargetTriple(allocator, raw)).ptr;
    tc.sox = std.mem.eql(u8, raw, "aarch64-sox") or std.mem.eql(u8, raw, "x86_64-sox");
}

/// Expand a `--target` shorthand alias into a null-terminated target triple,
/// or return a copy of `raw` when it is already a triple.
pub fn expandTargetTriple(allocator: std.mem.Allocator, raw: []const u8) ![:0]const u8 {
    const eql = std.mem.eql;
    if (eql(u8, raw, "macos") or eql(u8, raw, "macos-arm"))
        return macosTripleForArch(allocator, "aarch64");
    if (eql(u8, raw, "macos-x86"))
        return macosTripleForArch(allocator, "x86_64");
    const expanded: []const u8 = if (eql(u8, raw, "wasm") or eql(u8, raw, "wasm32") or eql(u8, raw, "emscripten"))
        "wasm32-unknown-emscripten"
    else if (eql(u8, raw, "wasm64"))
        "wasm64-unknown-emscripten"
    else if (eql(u8, raw, "linux") or eql(u8, raw, "linux-x86"))
        "x86_64-linux-gnu"
    else if (eql(u8, raw, "linux-arm"))
        "aarch64-linux-gnu"
    else if (eql(u8, raw, "linux-musl"))
        "x86_64-linux-musl"
    else if (eql(u8, raw, "linux-musl-arm"))
        "aarch64-linux-musl"
    else if (eql(u8, raw, "windows"))
        "x86_64-windows-msvc"
    else if (eql(u8, raw, "windows-gnu"))
        "x86_64-windows-gnu"
    else if (eql(u8, raw, "ios") or eql(u8, raw, "ios-arm"))
        "arm64-apple-ios15.0"
    else if (eql(u8, raw, "ios-sim") or eql(u8, raw, "ios-sim-arm"))
        "arm64-apple-ios15.0-simulator"
    else if (eql(u8, raw, "ios-sim-x86"))
        "x86_64-apple-ios15.0-simulator"
    else if (eql(u8, raw, "android") or eql(u8, raw, "android-arm64"))
        "aarch64-linux-android21"
    else if (eql(u8, raw, "android-x86_64"))
        "x86_64-linux-android21"
    else if (eql(u8, raw, "aarch64-none") or eql(u8, raw, "aarch64-sox"))
        "aarch64-unknown-none-elf"
    else if (eql(u8, raw, "x86_64-none") or eql(u8, raw, "x86_64-sox"))
        "x86_64-unknown-none-elf"
    else if (eql(u8, raw, "x86_64-uefi"))
        "x86_64-unknown-uefi"
    else
        raw;
    return allocator.dupeZ(u8, expanded);
}

/// Common library paths for the host OS, computed at comptime.
pub const host_lib_paths = blk: {
    var paths: []const []const u8 = &.{};
    if (builtin.os.tag == .macos) {
        if (builtin.cpu.arch == .aarch64) {
            // Apple Silicon Homebrew
            paths = &.{ "/opt/homebrew/lib", "/usr/local/lib" };
        } else {
            // Intel Mac Homebrew
            paths = &.{"/usr/local/lib"};
        }
    } else if (builtin.os.tag == .linux) {
        paths = &.{ "/usr/local/lib", "/usr/lib" };
    }
    break :blk paths;
};
