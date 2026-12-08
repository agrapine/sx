//! `@cpu.has(…)` in emitted LLVM IR. A feature that the baseline subtarget
//! enables folds to true. A feature of another architecture, and one with no
//! probe on the target OS, folds to false. Every other feature reads a bit of
//! one module-private probe word: bit 63 marks the word as probed, and bit
//! `i` (0..62) is entry `i` of the probe table of the target. The first read
//! calls a cold helper that probes the CPU and stores the word.
const std = @import("std");
const llvm = @import("../../llvm_api.zig");
const c = llvm.c;
const emit = @import("../../ir/emit_llvm.zig");
const cpu_features = @import("../../cpu_features.zig");

const LLVMEmitter = emit.LLVMEmitter;
const TargetConfig = @import("../../target.zig").TargetConfig;

/// How the probe reads one feature.
pub const Probe = union(enum) {
    /// `cpuid(leaf, subleaf)`, register `reg` (0 eax, 1 ebx, 2 ecx, 3 edx), `bit`.
    /// `os` is the XCR0 mask that `xgetbv(0)` must show (0: none).
    cpuid: struct { leaf: u32, subleaf: u32 = 0, reg: u2, bit: u5, os: u32 = 0 },
    /// Every one of `bits` of `getauxval(at)`.
    auxval: struct { at: u8, bits: []const u6 },
    /// Every one of the `sysctlbyname` keys is present and non-zero.
    sysctl: []const SysctlKey,
    /// `IsProcessorFeaturePresent(feature)` of kernel32 is non-zero.
    windows: u32,
};

/// A `sysctlbyname` key. macOS 11 has no `hw.optional.arm.FEAT_*` keys: there
/// the key reads `fallback`, the name that macOS 11 gives the feature.
pub const SysctlKey = struct {
    name: [:0]const u8,
    fallback: ?[:0]const u8 = null,
};

pub const Entry = struct {
    /// The LLVM feature, as `cpu_features` names it.
    llvm_name: []const u8,
    probe: Probe,
};

const AT_HWCAP: u8 = 16;
const AT_HWCAP2: u8 = 26;
/// XCR0 bits 1 and 2: SSE and AVX state.
const XCR0_AVX: u32 = 0x06;
/// XCR0 bits 1, 2, 5, 6 and 7: SSE, AVX, opmask and ZMM state.
const XCR0_AVX512: u32 = 0xE6;
/// XCR0 bit 19: the extended general-purpose registers of APX.
const XCR0_APX: u32 = 1 << 19;
/// CPUID.(7,1):EDX bit 21, APX_F, gives every APX feature that LLVM names.
fn apx(name: []const u8) Entry {
    return .{ .llvm_name = name, .probe = .{ .cpuid = .{ .leaf = 7, .subleaf = 1, .reg = 3, .bit = 21, .os = XCR0_APX } } };
}

/// x86-64. Extended leaves (0x8000_0001) and leaf 7 are guarded by the
/// maximum leaf that leaf 0 and 0x8000_0000 report.
pub const x86_table = [_]Entry{
    .{ .llvm_name = "sse3", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 0 } } },
    .{ .llvm_name = "pclmul", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 1 } } },
    .{ .llvm_name = "ssse3", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 9 } } },
    .{ .llvm_name = "fma", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 12, .os = XCR0_AVX } } },
    .{ .llvm_name = "cx16", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 13 } } },
    .{ .llvm_name = "sse4.1", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 19 } } },
    .{ .llvm_name = "sse4.2", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 20 } } },
    .{ .llvm_name = "crc32", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 20 } } },
    .{ .llvm_name = "movbe", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 22 } } },
    .{ .llvm_name = "popcnt", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 23 } } },
    .{ .llvm_name = "aes", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 25 } } },
    .{ .llvm_name = "avx", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 28, .os = XCR0_AVX } } },
    .{ .llvm_name = "f16c", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 29, .os = XCR0_AVX } } },
    .{ .llvm_name = "rdrnd", .probe = .{ .cpuid = .{ .leaf = 1, .reg = 2, .bit = 30 } } },
    .{ .llvm_name = "bmi", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 3 } } },
    .{ .llvm_name = "avx2", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 5, .os = XCR0_AVX } } },
    .{ .llvm_name = "bmi2", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 8 } } },
    .{ .llvm_name = "avx512f", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 16, .os = XCR0_AVX512 } } },
    .{ .llvm_name = "avx512dq", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 17, .os = XCR0_AVX512 } } },
    .{ .llvm_name = "rdseed", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 18 } } },
    .{ .llvm_name = "adx", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 19 } } },
    .{ .llvm_name = "avx512ifma", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 21, .os = XCR0_AVX512 } } },
    .{ .llvm_name = "avx512cd", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 28, .os = XCR0_AVX512 } } },
    .{ .llvm_name = "sha", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 29 } } },
    .{ .llvm_name = "avx512bw", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 30, .os = XCR0_AVX512 } } },
    .{ .llvm_name = "avx512vl", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 1, .bit = 31, .os = XCR0_AVX512 } } },
    .{ .llvm_name = "avx512vbmi", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 2, .bit = 1, .os = XCR0_AVX512 } } },
    // OSPKE: the CPU has PKU and the OS enabled it.
    .{ .llvm_name = "pku", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 2, .bit = 4 } } },
    .{ .llvm_name = "gfni", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 2, .bit = 8 } } },
    .{ .llvm_name = "vaes", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 2, .bit = 9, .os = XCR0_AVX } } },
    .{ .llvm_name = "vpclmulqdq", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 2, .bit = 10, .os = XCR0_AVX } } },
    .{ .llvm_name = "avx512vnni", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 2, .bit = 11, .os = XCR0_AVX512 } } },
    .{ .llvm_name = "avx512bitalg", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 2, .bit = 12, .os = XCR0_AVX512 } } },
    .{ .llvm_name = "avx512vpopcntdq", .probe = .{ .cpuid = .{ .leaf = 7, .reg = 2, .bit = 14, .os = XCR0_AVX512 } } },
    .{ .llvm_name = "lzcnt", .probe = .{ .cpuid = .{ .leaf = 0x8000_0001, .reg = 2, .bit = 5 } } },
    .{ .llvm_name = "sse4a", .probe = .{ .cpuid = .{ .leaf = 0x8000_0001, .reg = 2, .bit = 6 } } },
    .{ .llvm_name = "prfchw", .probe = .{ .cpuid = .{ .leaf = 0x8000_0001, .reg = 2, .bit = 8 } } },
    apx("egpr"),
    apx("push2pop2"),
    apx("ppx"),
    apx("ndd"),
    apx("ccmp"),
    apx("nf"),
    apx("cf"),
    apx("zu"),
};

/// AArch64 Linux and Android: `getauxval(AT_HWCAP)` and `AT_HWCAP2`. A
/// compound feature needs every bit that LLVM folds into it.
pub const aarch64_linux_table = [_]Entry{
    .{ .llvm_name = "aes", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{ 3, 4 } } } },
    .{ .llvm_name = "sha2", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{ 5, 6 } } } },
    .{ .llvm_name = "crc", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{7} } } },
    .{ .llvm_name = "lse", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{8} } } },
    .{ .llvm_name = "fullfp16", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{ 9, 10 } } } },
    .{ .llvm_name = "rdm", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{12} } } },
    .{ .llvm_name = "jsconv", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{13} } } },
    .{ .llvm_name = "complxnum", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{14} } } },
    .{ .llvm_name = "rcpc", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{15} } } },
    .{ .llvm_name = "sha3", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{ 5, 6, 17, 21 } } } },
    .{ .llvm_name = "sm4", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{ 18, 19 } } } },
    .{ .llvm_name = "dotprod", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{20} } } },
    .{ .llvm_name = "sve", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{22} } } },
    .{ .llvm_name = "fp16fml", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{23} } } },
    .{ .llvm_name = "dit", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{24} } } },
    .{ .llvm_name = "flagm", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{27} } } },
    .{ .llvm_name = "ssbs", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{28} } } },
    .{ .llvm_name = "sb", .probe = .{ .auxval = .{ .at = AT_HWCAP, .bits = &.{29} } } },
    .{ .llvm_name = "sve2", .probe = .{ .auxval = .{ .at = AT_HWCAP2, .bits = &.{1} } } },
    .{ .llvm_name = "i8mm", .probe = .{ .auxval = .{ .at = AT_HWCAP2, .bits = &.{13} } } },
    .{ .llvm_name = "bf16", .probe = .{ .auxval = .{ .at = AT_HWCAP2, .bits = &.{14} } } },
    .{ .llvm_name = "rand", .probe = .{ .auxval = .{ .at = AT_HWCAP2, .bits = &.{16} } } },
    .{ .llvm_name = "bti", .probe = .{ .auxval = .{ .at = AT_HWCAP2, .bits = &.{17} } } },
    .{ .llvm_name = "mte", .probe = .{ .auxval = .{ .at = AT_HWCAP2, .bits = &.{18} } } },
};

/// AArch64 Darwin: the `hw.optional.arm.FEAT_*` keys of `sysctlbyname`. On
/// macOS 11, every Apple arm64 CPU has AES, PMULL, SHA1 and SHA256, and
/// `hw.optional.arm64` stands for them.
pub const aarch64_darwin_table = [_]Entry{
    .{ .llvm_name = "aes", .probe = .{ .sysctl = &.{ armKey("FEAT_AES", "hw.optional.arm64"), armKey("FEAT_PMULL", "hw.optional.arm64") } } },
    .{ .llvm_name = "sha2", .probe = .{ .sysctl = &.{ armKey("FEAT_SHA1", "hw.optional.arm64"), armKey("FEAT_SHA256", "hw.optional.arm64") } } },
    .{ .llvm_name = "sha3", .probe = .{ .sysctl = &.{
        armKey("FEAT_SHA1", "hw.optional.arm64"),
        armKey("FEAT_SHA256", "hw.optional.arm64"),
        armKey("FEAT_SHA3", "hw.optional.armv8_2_sha3"),
        armKey("FEAT_SHA512", "hw.optional.armv8_2_sha512"),
    } } },
    .{ .llvm_name = "crc", .probe = .{ .sysctl = &.{.{ .name = "hw.optional.armv8_crc32" }} } },
    .{ .llvm_name = "lse", .probe = .{ .sysctl = &.{armKey("FEAT_LSE", "hw.optional.armv8_1_atomics")} } },
    .{ .llvm_name = "fullfp16", .probe = .{ .sysctl = &.{armKey("FEAT_FP16", "hw.optional.neon_fp16")} } },
    .{ .llvm_name = "rdm", .probe = .{ .sysctl = &.{armKey("FEAT_RDM", null)} } },
    .{ .llvm_name = "dotprod", .probe = .{ .sysctl = &.{armKey("FEAT_DotProd", null)} } },
    .{ .llvm_name = "fp16fml", .probe = .{ .sysctl = &.{armKey("FEAT_FHM", "hw.optional.armv8_2_fhm")} } },
    .{ .llvm_name = "complxnum", .probe = .{ .sysctl = &.{armKey("FEAT_FCMA", "hw.optional.armv8_3_compnum")} } },
    .{ .llvm_name = "i8mm", .probe = .{ .sysctl = &.{armKey("FEAT_I8MM", null)} } },
    .{ .llvm_name = "bf16", .probe = .{ .sysctl = &.{armKey("FEAT_BF16", null)} } },
    .{ .llvm_name = "bti", .probe = .{ .sysctl = &.{armKey("FEAT_BTI", null)} } },
    .{ .llvm_name = "mte", .probe = .{ .sysctl = &.{armKey("FEAT_MTE2", null)} } },
    .{ .llvm_name = "sme", .probe = .{ .sysctl = &.{armKey("FEAT_SME", null)} } },
    .{ .llvm_name = "sme2", .probe = .{ .sysctl = &.{armKey("FEAT_SME2", null)} } },
};

fn armKey(comptime feat: []const u8, fallback: ?[:0]const u8) SysctlKey {
    return .{ .name = "hw.optional.arm." ++ feat, .fallback = fallback };
}

/// AArch64 Windows: the `PF_ARM_*` features of `IsProcessorFeaturePresent`.
pub const aarch64_windows_table = [_]Entry{
    .{ .llvm_name = "aes", .probe = .{ .windows = 30 } },
    .{ .llvm_name = "sha2", .probe = .{ .windows = 30 } },
    .{ .llvm_name = "crc", .probe = .{ .windows = 31 } },
    .{ .llvm_name = "lse", .probe = .{ .windows = 34 } },
    .{ .llvm_name = "dotprod", .probe = .{ .windows = 43 } },
    .{ .llvm_name = "jsconv", .probe = .{ .windows = 44 } },
    .{ .llvm_name = "rcpc", .probe = .{ .windows = 45 } },
};

/// The probe table of the target, or null for a target with no probes. A
/// freestanding target (`.none`, `.sox`, `.uefi`) runs no probe.
pub fn tableFor(e: *const LLVMEmitter) ?[]const Entry {
    const tc = e.target_config;
    if (tc.isFreestanding()) return null;
    if (tc.isX86_64()) return &x86_table;
    if (tc.isAarch64()) {
        if (tc.isLinux() or tc.isAndroid()) return &aarch64_linux_table;
        if (tc.isMacOS() or tc.isIOS()) return &aarch64_darwin_table;
        if (tc.isWindows()) return &aarch64_windows_table;
    }
    return null;
}

/// For each entry of `table`, the entries that LLVM enables with it: bit `k`
/// of `out[i]` is set when `+table[i]` turns on `table[k]` in the `generic`
/// subtarget of `tc`'s triple, and the `generic` subtarget does not have it.
/// A `@cpu.enable` body may use what its features imply, so a probe gives a
/// feature only with every entry that it implies.
pub fn implications(tc: TargetConfig, table: []const Entry, out: []u64) void {
    std.debug.assert(out.len == table.len);
    var names_buf: [63][*:0]const u8 = undefined;
    const names = names_buf[0..table.len];
    for (table, names) |entry, *name| name.* = cpuFeatureName(entry.llvm_name);
    var generic = tc;
    generic.cpu = "generic";
    generic.features = "";
    var base_buf: [63]?bool = undefined;
    const base = base_buf[0..table.len];
    generic.baselineHasFeatures(names, base);
    var with_buf: [63]?bool = undefined;
    const with = with_buf[0..table.len];
    var flag_buf: [64]u8 = undefined;
    for (table, out, 0..) |entry, *mask, i| {
        mask.* = 0;
        var with_one = generic;
        with_one.features = (std.fmt.bufPrintZ(&flag_buf, "+{s}", .{entry.llvm_name}) catch unreachable).ptr;
        with_one.baselineHasFeatures(names, with);
        for (with, base, 0..) |on, before, k| {
            if (k == i) continue;
            if ((on orelse false) and !(before orelse false)) mask.* |= @as(u64, 1) << @intCast(k);
        }
    }
}

/// The catalog's zero-terminated spelling of `llvm_name`.
fn cpuFeatureName(llvm_name: []const u8) [*:0]const u8 {
    for (cpu_features.features) |f| {
        if (std.mem.eql(u8, f.llvm_name, llvm_name)) return f.llvm_name.ptr;
    }
    unreachable;
}

fn targetArch(e: *const LLVMEmitter) ?cpu_features.Arch {
    const tc = e.target_config;
    if (tc.isX86_64()) return .x86;
    if (tc.isAarch64()) return .aarch64;
    if (tc.isWasm()) return .wasm;
    return null;
}

/// `@cpu.has(features)` as an `i1`.
pub fn emitCpuHas(e: *LLVMEmitter, features: []const u16) c.LLVMValueRef {
    const i1_ty = c.LLVMInt1TypeInContext(e.context);
    const arch = targetArch(e);
    var mask: u64 = 0;
    for (features) |index| {
        const f = cpu_features.features[index];
        if (arch != f.arch) return c.LLVMConstInt(i1_ty, 0, 0);
        if (e.target_config.baselineHasFeature(f.llvm_name.ptr) orelse false) continue;
        const table = tableFor(e) orelse return c.LLVMConstInt(i1_ty, 0, 0);
        const bit = entryIndex(table, f.llvm_name) orelse return c.LLVMConstInt(i1_ty, 0, 0);
        mask |= @as(u64, 1) << @intCast(bit);
    }
    if (mask == 0) return c.LLVMConstInt(i1_ty, 1, 0);
    const word = probeWord(e);
    const i64_ty = c.LLVMInt64TypeInContext(e.context);
    const masked = c.LLVMBuildAnd(e.builder, word, c.LLVMConstInt(i64_ty, mask, 0), "cpu.masked");
    return c.LLVMBuildICmp(e.builder, c.LLVMIntEQ, masked, c.LLVMConstInt(i64_ty, mask, 0), "cpu.has");
}

fn entryIndex(table: []const Entry, llvm_name: []const u8) ?usize {
    for (table, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.llvm_name, llvm_name)) return i;
    }
    return null;
}

const word_name = "__sx_cpu_features";
const probe_name = "__sx_cpu_probe";

/// The probe word: a monotonic load of the global, and on a word without
/// bit 63, the value the cold helper probes and stores.
fn probeWord(e: *LLVMEmitter) c.LLVMValueRef {
    const i64_ty = c.LLVMInt64TypeInContext(e.context);
    const global = c.LLVMGetNamedGlobal(e.llvm_module, word_name) orelse blk: {
        const g = c.LLVMAddGlobal(e.llvm_module, i64_ty, word_name);
        c.LLVMSetLinkage(g, c.LLVMInternalLinkage);
        c.LLVMSetInitializer(g, c.LLVMConstInt(i64_ty, 0, 0));
        c.LLVMSetAlignment(g, 8);
        break :blk g;
    };
    const helper = c.LLVMGetNamedFunction(e.llvm_module, probe_name) orelse emitProbeHelper(e, global);
    const loaded = c.LLVMBuildLoad2(e.builder, i64_ty, global, "cpu.word");
    c.LLVMSetOrdering(loaded, c.LLVMAtomicOrderingMonotonic);
    c.LLVMSetAlignment(loaded, 8);
    const probed = c.LLVMBuildICmp(e.builder, c.LLVMIntSLT, loaded, c.LLVMConstInt(i64_ty, 0, 0), "cpu.probed");

    const func = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(e.builder));
    const here = c.LLVMGetInsertBlock(e.builder);
    const slow = c.LLVMAppendBasicBlockInContext(e.context, func, "cpu.probe");
    const join = c.LLVMAppendBasicBlockInContext(e.context, func, "cpu.join");
    _ = c.LLVMBuildCondBr(e.builder, probed, join, slow);
    c.LLVMPositionBuilderAtEnd(e.builder, slow);
    const helper_ty = c.LLVMFunctionType(i64_ty, null, 0, 0);
    const fresh = c.LLVMBuildCall2(e.builder, helper_ty, helper, null, 0, "cpu.fresh");
    _ = c.LLVMBuildBr(e.builder, join);
    c.LLVMPositionBuilderAtEnd(e.builder, join);
    const phi = c.LLVMBuildPhi(e.builder, i64_ty, "cpu.word.all");
    var values = [2]c.LLVMValueRef{ loaded, fresh };
    var blocks = [2]c.LLVMBasicBlockRef{ here, slow };
    c.LLVMAddIncoming(phi, &values, &blocks, 2);
    return phi;
}

fn addFnAttr(e: *LLVMEmitter, func: c.LLVMValueRef, name: []const u8) void {
    const kind = c.LLVMGetEnumAttributeKindForName(name.ptr, name.len);
    c.LLVMAddAttributeAtIndex(func, @bitCast(@as(i32, -1)), c.LLVMCreateEnumAttribute(e.context, kind, 0));
}

/// `internal noinline cold i64 @__sx_cpu_probe()`: probes every entry of the
/// target's table, stores the word with bit 63 set, and returns it. The
/// probe is idempotent, so two threads that race store the same word.
fn emitProbeHelper(e: *LLVMEmitter, global: c.LLVMValueRef) c.LLVMValueRef {
    const i64_ty = c.LLVMInt64TypeInContext(e.context);
    const fn_ty = c.LLVMFunctionType(i64_ty, null, 0, 0);
    const func = c.LLVMAddFunction(e.llvm_module, probe_name, fn_ty);
    c.LLVMSetLinkage(func, c.LLVMInternalLinkage);
    addFnAttr(e, func, "noinline");
    addFnAttr(e, func, "cold");
    addFnAttr(e, func, "nounwind");

    const saved_block = c.LLVMGetInsertBlock(e.builder);
    defer c.LLVMPositionBuilderAtEnd(e.builder, saved_block);
    const entry = c.LLVMAppendBasicBlockInContext(e.context, func, "entry");
    c.LLVMPositionBuilderAtEnd(e.builder, entry);

    const table = tableFor(e) orelse &.{};
    const errno_ptr = if (callsLibc(e, table)) errnoLocation(e) else null;
    const i32_ty = c.LLVMInt32TypeInContext(e.context);
    const saved_errno = if (errno_ptr) |p| c.LLVMBuildLoad2(e.builder, i32_ty, p, "errno.saved") else null;

    var has_buf: [63]c.LLVMValueRef = undefined;
    const has = has_buf[0..table.len];
    if (e.target_config.isX86_64()) {
        x86Probes(e, table, has);
    } else for (table, has) |entry_, *out| {
        out.* = switch (entry_.probe) {
            .auxval => |a| auxvalHas(e, a.at, a.bits),
            .sysctl => |keys| sysctlHas(e, keys),
            .windows => |pf| windowsHas(e, pf),
            .cpuid => unreachable,
        };
    }
    var implied_buf: [63]u64 = undefined;
    const implied = implied_buf[0..table.len];
    implications(e.target_config, table, implied);
    var word = c.LLVMConstInt(i64_ty, @as(u64, 1) << 63, 0);
    for (has, implied, 0..) |own, mask, i| {
        var all = own;
        for (0..table.len) |k| {
            if (mask >> @intCast(k) & 1 == 1) all = c.LLVMBuildAnd(e.builder, all, has[k], "");
        }
        word = setBit(e, word, all, i);
    }

    if (errno_ptr) |p| _ = c.LLVMBuildStore(e.builder, saved_errno, p);
    const store = c.LLVMBuildStore(e.builder, word, global);
    c.LLVMSetOrdering(store, c.LLVMAtomicOrderingMonotonic);
    c.LLVMSetAlignment(store, 8);
    _ = c.LLVMBuildRet(e.builder, word);
    return func;
}

/// True when a probe of `table` calls the C library, which may set `errno`.
fn callsLibc(e: *const LLVMEmitter, table: []const Entry) bool {
    for (table) |entry| switch (entry.probe) {
        .auxval, .sysctl => return true,
        .cpuid => |p| if (p.os == XCR0_AVX512 and darwinX86(e)) return true,
        .windows => {},
    };
    return false;
}

/// XNU gives a thread the ZMM state at its first AVX-512 instruction, so
/// XCR0 does not show it before: on Darwin x86-64, `hw.optional.avx512f`
/// tells that the OS supports AVX-512.
fn darwinX86(e: *const LLVMEmitter) bool {
    const tc = e.target_config;
    return tc.isX86_64() and (tc.isMacOS() or tc.isIOS());
}

fn windowsHas(e: *LLVMEmitter, feature: u32) c.LLVMValueRef {
    const i32_ty = c.LLVMInt32TypeInContext(e.context);
    var param = [1]c.LLVMTypeRef{i32_ty};
    const fn_ty = c.LLVMFunctionType(i32_ty, &param, 1, 0);
    const name = "IsProcessorFeaturePresent";
    const func = c.LLVMGetNamedFunction(e.llvm_module, name) orelse blk: {
        linkKernel32(e);
        break :blk c.LLVMAddFunction(e.llvm_module, name, fn_ty);
    };
    var args = [1]c.LLVMValueRef{c.LLVMConstInt(i32_ty, feature, 0)};
    const value = c.LLVMBuildCall2(e.builder, fn_ty, func, &args, 1, "pf");
    return c.LLVMBuildICmp(e.builder, c.LLVMIntNE, value, c.LLVMConstInt(i32_ty, 0, 0), "");
}

/// The object asks the linker for kernel32.lib, which has
/// `IsProcessorFeaturePresent`.
fn linkKernel32(e: *LLVMEmitter) void {
    const option = "/DEFAULTLIB:kernel32.lib";
    var strings = [1]c.LLVMMetadataRef{c.LLVMMDStringInContext2(e.context, option, option.len)};
    const node = c.LLVMMDNodeInContext2(e.context, &strings, 1);
    c.LLVMAddNamedMetadataOperand(e.llvm_module, "llvm.linker.options", c.LLVMMetadataAsValue(e.context, node));
}

fn setBit(e: *LLVMEmitter, word: c.LLVMValueRef, has: c.LLVMValueRef, bit: usize) c.LLVMValueRef {
    const i64_ty = c.LLVMInt64TypeInContext(e.context);
    const wide = c.LLVMBuildZExt(e.builder, has, i64_ty, "");
    const shifted = c.LLVMBuildShl(e.builder, wide, c.LLVMConstInt(i64_ty, bit, 0), "");
    return c.LLVMBuildOr(e.builder, word, shifted, "");
}

/// The address of the thread's `errno`, or null on a target whose libc
/// accessor is not known here.
fn errnoLocation(e: *LLVMEmitter) ?c.LLVMValueRef {
    const tc = e.target_config;
    const name: [:0]const u8 = if (tc.isAndroid())
        "__errno"
    else if (tc.isLinux())
        "__errno_location"
    else if (tc.isMacOS() or tc.isIOS())
        "__error"
    else
        return null;
    const fn_ty = c.LLVMFunctionType(e.cached_ptr, null, 0, 0);
    const func = c.LLVMGetNamedFunction(e.llvm_module, name) orelse c.LLVMAddFunction(e.llvm_module, name, fn_ty);
    return c.LLVMBuildCall2(e.builder, fn_ty, func, null, 0, "errno.ptr");
}

fn auxvalHas(e: *LLVMEmitter, at: u8, bits: []const u6) c.LLVMValueRef {
    const i64_ty = c.LLVMInt64TypeInContext(e.context);
    var param = [1]c.LLVMTypeRef{i64_ty};
    const fn_ty = c.LLVMFunctionType(i64_ty, &param, 1, 0);
    const func = c.LLVMGetNamedFunction(e.llvm_module, "getauxval") orelse c.LLVMAddFunction(e.llvm_module, "getauxval", fn_ty);
    var args = [1]c.LLVMValueRef{c.LLVMConstInt(i64_ty, at, 0)};
    const value = c.LLVMBuildCall2(e.builder, fn_ty, func, &args, 1, "hwcap");
    var mask: u64 = 0;
    for (bits) |b| mask |= @as(u64, 1) << b;
    const masked = c.LLVMBuildAnd(e.builder, value, c.LLVMConstInt(i64_ty, mask, 0), "");
    return c.LLVMBuildICmp(e.builder, c.LLVMIntEQ, masked, c.LLVMConstInt(i64_ty, mask, 0), "");
}

fn sysctlHas(e: *LLVMEmitter, keys: []const SysctlKey) c.LLVMValueRef {
    var all = c.LLVMConstInt(c.LLVMInt1TypeInContext(e.context), 1, 0);
    for (keys) |key| {
        const found, const on = sysctlRead(e, key.name);
        const value = if (key.fallback) |fallback| blk: {
            _, const old_on = sysctlRead(e, fallback);
            break :blk c.LLVMBuildSelect(e.builder, found, on, old_on, "");
        } else on;
        all = c.LLVMBuildAnd(e.builder, all, value, "");
    }
    return all;
}

/// `sysctlbyname(name)` as two `i1`: the key exists, and the key exists and
/// is non-zero.
fn sysctlRead(e: *LLVMEmitter, key: [:0]const u8) struct { c.LLVMValueRef, c.LLVMValueRef } {
    const i32_ty = c.LLVMInt32TypeInContext(e.context);
    const i64_ty = c.LLVMInt64TypeInContext(e.context);
    const ptr = e.cached_ptr;
    var params = [5]c.LLVMTypeRef{ ptr, ptr, ptr, ptr, i64_ty };
    const fn_ty = c.LLVMFunctionType(i32_ty, &params, 5, 0);
    const func = c.LLVMGetNamedFunction(e.llvm_module, "sysctlbyname") orelse c.LLVMAddFunction(e.llvm_module, "sysctlbyname", fn_ty);
    const value_slot = c.LLVMBuildAlloca(e.builder, i32_ty, "sysctl.value");
    const size_slot = c.LLVMBuildAlloca(e.builder, i64_ty, "sysctl.size");
    _ = c.LLVMBuildStore(e.builder, c.LLVMConstInt(i32_ty, 0, 0), value_slot);
    _ = c.LLVMBuildStore(e.builder, c.LLVMConstInt(i64_ty, 4, 0), size_slot);
    const name = c.LLVMBuildGlobalStringPtr(e.builder, key.ptr, "sysctl.key");
    var args = [5]c.LLVMValueRef{ name, value_slot, size_slot, c.LLVMConstNull(ptr), c.LLVMConstInt(i64_ty, 0, 0) };
    const ret = c.LLVMBuildCall2(e.builder, fn_ty, func, &args, 5, "sysctl.ret");
    const value = c.LLVMBuildLoad2(e.builder, i32_ty, value_slot, "sysctl.v");
    const found = c.LLVMBuildICmp(e.builder, c.LLVMIntEQ, ret, c.LLVMConstInt(i32_ty, 0, 0), "");
    const on = c.LLVMBuildAnd(e.builder, found, c.LLVMBuildICmp(e.builder, c.LLVMIntNE, value, c.LLVMConstInt(i32_ty, 0, 0), ""), "");
    return .{ found, on };
}

/// `cpuid(leaf, subleaf)` as `{eax, ebx, ecx, edx}`. `rbx` is saved in a
/// scratch register around the instruction, so the asm is safe where `rbx`
/// is the PIC base or the frame pointer is kept.
fn cpuid(e: *LLVMEmitter, leaf: c.LLVMValueRef, subleaf: c.LLVMValueRef) c.LLVMValueRef {
    const i32_ty = c.LLVMInt32TypeInContext(e.context);
    var fields = [4]c.LLVMTypeRef{ i32_ty, i32_ty, i32_ty, i32_ty };
    const ret_ty = c.LLVMStructTypeInContext(e.context, &fields, 4, 0);
    var params = [2]c.LLVMTypeRef{ i32_ty, i32_ty };
    const fn_ty = c.LLVMFunctionType(ret_ty, &params, 2, 0);
    const text = "xchgq %rbx, ${1:q}\n\tcpuid\n\txchgq %rbx, ${1:q}";
    const constraints = "={ax},=r,={cx},={dx},0,2,~{dirflag},~{fpsr},~{flags}";
    const asm_val = c.LLVMGetInlineAsm(fn_ty, text, text.len, constraints, constraints.len, 0, 0, c.LLVMInlineAsmDialectATT, 0);
    var args = [2]c.LLVMValueRef{ leaf, subleaf };
    return c.LLVMBuildCall2(e.builder, fn_ty, asm_val, &args, 2, "cpuid");
}

fn xgetbv0(e: *LLVMEmitter) c.LLVMValueRef {
    const i32_ty = c.LLVMInt32TypeInContext(e.context);
    var fields = [2]c.LLVMTypeRef{ i32_ty, i32_ty };
    const ret_ty = c.LLVMStructTypeInContext(e.context, &fields, 2, 0);
    var params = [1]c.LLVMTypeRef{i32_ty};
    const fn_ty = c.LLVMFunctionType(ret_ty, &params, 1, 0);
    const text = "xgetbv";
    const constraints = "={ax},={dx},{cx},~{dirflag},~{fpsr},~{flags}";
    const asm_val = c.LLVMGetInlineAsm(fn_ty, text, text.len, constraints, constraints.len, 1, 0, c.LLVMInlineAsmDialectATT, 0);
    var args = [1]c.LLVMValueRef{c.LLVMConstInt(i32_ty, 0, 0)};
    const pair = c.LLVMBuildCall2(e.builder, fn_ty, asm_val, &args, 1, "xgetbv");
    return c.LLVMBuildExtractValue(e.builder, pair, 0, "xcr0");
}

/// The x86 probes. Leaf 1 runs always. Leaf 7 runs when leaf 0 reports it,
/// subleaf (7,1) when leaf 7 reports it, and 0x8000_0001 when 0x8000_0000
/// reports it. A skipped leaf reads as 0. `xgetbv` runs only when leaf 1
/// reports OSXSAVE (ECX bit 27).
fn x86Probes(e: *LLVMEmitter, table: []const Entry, out: []c.LLVMValueRef) void {
    const i32_ty = c.LLVMInt32TypeInContext(e.context);
    const zero = c.LLVMConstInt(i32_ty, 0, 0);
    const max_leaf = c.LLVMBuildExtractValue(e.builder, cpuid(e, zero, zero), 0, "max.leaf");
    const max_ext = c.LLVMBuildExtractValue(e.builder, cpuid(e, c.LLVMConstInt(i32_ty, 0x8000_0000, 0), zero), 0, "max.ext");
    const leaf1 = cpuid(e, c.LLVMConstInt(i32_ty, 1, 0), zero);
    const leaf7 = guardedCpuid(e, max_leaf, 7, 0);
    const max_sub7 = c.LLVMBuildExtractValue(e.builder, leaf7, 0, "max.sub7");
    const leaf7_1 = guardedCpuid(e, max_sub7, 7, 1);
    const ext1 = guardedCpuid(e, max_ext, 0x8000_0001, 0);

    const ecx1 = c.LLVMBuildExtractValue(e.builder, leaf1, 2, "");
    const osxsave = c.LLVMBuildICmp(e.builder, c.LLVMIntNE, c.LLVMBuildAnd(e.builder, ecx1, c.LLVMConstInt(i32_ty, 1 << 27, 0), ""), zero, "osxsave");
    const xcr0 = guardedXgetbv(e, osxsave);
    const darwin_avx512: ?c.LLVMValueRef = if (darwinX86(e)) sysctlRead(e, "hw.optional.avx512f")[1] else null;

    for (table, out) |entry, *has| {
        const p = entry.probe.cpuid;
        const regs = switch (p.leaf) {
            1 => leaf1,
            7 => if (p.subleaf == 1) leaf7_1 else leaf7,
            0x8000_0001 => ext1,
            else => unreachable,
        };
        const reg = c.LLVMBuildExtractValue(e.builder, regs, p.reg, "");
        const bit = c.LLVMBuildAnd(e.builder, reg, c.LLVMConstInt(i32_ty, @as(u64, 1) << p.bit, 0), "");
        has.* = c.LLVMBuildICmp(e.builder, c.LLVMIntNE, bit, zero, "");
        if (p.os != 0) {
            const os_mask = if (p.os == XCR0_AVX512 and darwin_avx512 != null) XCR0_AVX else p.os;
            const state = c.LLVMBuildAnd(e.builder, xcr0, c.LLVMConstInt(i32_ty, os_mask, 0), "");
            has.* = c.LLVMBuildAnd(e.builder, has.*, c.LLVMBuildICmp(e.builder, c.LLVMIntEQ, state, c.LLVMConstInt(i32_ty, os_mask, 0), ""), "");
            if (p.os == XCR0_AVX512) if (darwin_avx512) |os_on| {
                has.* = c.LLVMBuildAnd(e.builder, has.*, os_on, "");
            };
        }
    }
}

/// `cpuid(leaf, subleaf)` when `max >= max_needed`, else all zero, through a
/// branch. `max_needed` is `leaf` for a leaf and `subleaf` for a subleaf.
fn guardedCpuid(e: *LLVMEmitter, max: c.LLVMValueRef, leaf: u32, subleaf: u32) c.LLVMValueRef {
    const i32_ty = c.LLVMInt32TypeInContext(e.context);
    const needed = if (subleaf != 0) subleaf else leaf;
    const cond = c.LLVMBuildICmp(e.builder, c.LLVMIntUGE, max, c.LLVMConstInt(i32_ty, needed, 0), "");
    const func = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(e.builder));
    const here = c.LLVMGetInsertBlock(e.builder);
    const run = c.LLVMAppendBasicBlockInContext(e.context, func, "cpuid.run");
    const join = c.LLVMAppendBasicBlockInContext(e.context, func, "cpuid.join");
    _ = c.LLVMBuildCondBr(e.builder, cond, run, join);
    c.LLVMPositionBuilderAtEnd(e.builder, run);
    const regs = cpuid(e, c.LLVMConstInt(i32_ty, leaf, 0), c.LLVMConstInt(i32_ty, subleaf, 0));
    _ = c.LLVMBuildBr(e.builder, join);
    c.LLVMPositionBuilderAtEnd(e.builder, join);
    const phi = c.LLVMBuildPhi(e.builder, c.LLVMTypeOf(regs), "cpuid.regs");
    var values = [2]c.LLVMValueRef{ regs, c.LLVMConstNull(c.LLVMTypeOf(regs)) };
    var blocks = [2]c.LLVMBasicBlockRef{ run, here };
    c.LLVMAddIncoming(phi, &values, &blocks, 2);
    return phi;
}

fn guardedXgetbv(e: *LLVMEmitter, osxsave: c.LLVMValueRef) c.LLVMValueRef {
    const i32_ty = c.LLVMInt32TypeInContext(e.context);
    const func = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(e.builder));
    const here = c.LLVMGetInsertBlock(e.builder);
    const run = c.LLVMAppendBasicBlockInContext(e.context, func, "xgetbv.run");
    const join = c.LLVMAppendBasicBlockInContext(e.context, func, "xgetbv.join");
    _ = c.LLVMBuildCondBr(e.builder, osxsave, run, join);
    c.LLVMPositionBuilderAtEnd(e.builder, run);
    const xcr0 = xgetbv0(e);
    _ = c.LLVMBuildBr(e.builder, join);
    c.LLVMPositionBuilderAtEnd(e.builder, join);
    const phi = c.LLVMBuildPhi(e.builder, i32_ty, "xcr0.all");
    var values = [2]c.LLVMValueRef{ xcr0, c.LLVMConstInt(i32_ty, 0, 0) };
    var blocks = [2]c.LLVMBasicBlockRef{ run, here };
    c.LLVMAddIncoming(phi, &values, &blocks, 2);
    return phi;
}

test "every probe table names a feature of the catalog, of its architecture" {
    const tables = [_]struct { arch: cpu_features.Arch, entries: []const Entry }{
        .{ .arch = .x86, .entries = &x86_table },
        .{ .arch = .aarch64, .entries = &aarch64_linux_table },
        .{ .arch = .aarch64, .entries = &aarch64_darwin_table },
        .{ .arch = .aarch64, .entries = &aarch64_windows_table },
    };
    for (tables) |t| {
        try std.testing.expect(t.entries.len <= 63);
        for (t.entries) |entry| {
            var found = false;
            for (cpu_features.features) |f| {
                if (f.arch == t.arch and std.mem.eql(u8, f.llvm_name, entry.llvm_name)) found = true;
            }
            if (!found) std.debug.print("probe entry '{s}' is not a feature of the catalog\n", .{entry.llvm_name});
            try std.testing.expect(found);
        }
    }
}

fn tableBit(table: []const Entry, name: []const u8) u64 {
    return @as(u64, 1) << @intCast(entryIndex(table, name).?);
}

test "a probe gives a feature only with each entry that LLVM enables with it" {
    const Case = struct { triple: [*:0]const u8, table: []const Entry, feature: []const u8, implies: []const []const u8 };
    const cases = [_]Case{
        .{ .triple = "x86_64-linux-gnu", .table = &x86_table, .feature = "vpclmulqdq", .implies = &.{ "avx", "pclmul" } },
        .{ .triple = "x86_64-linux-gnu", .table = &x86_table, .feature = "vaes", .implies = &.{ "aes", "avx2" } },
        .{ .triple = "x86_64-linux-gnu", .table = &x86_table, .feature = "avx512bw", .implies = &.{"avx512f"} },
        .{ .triple = "aarch64-apple-darwin", .table = &aarch64_darwin_table, .feature = "sha3", .implies = &.{"sha2"} },
    };
    for (cases) |case| {
        var buf: [63]u64 = undefined;
        const masks = buf[0..case.table.len];
        implications(.{ .triple = case.triple }, case.table, masks);
        const mask = masks[entryIndex(case.table, case.feature).?];
        for (case.implies) |name| try std.testing.expect(mask & tableBit(case.table, name) != 0);
        // An implication of an implication is an implication.
        for (masks) |m| {
            for (0..case.table.len) |k| {
                if (m >> @intCast(k) & 1 == 1) try std.testing.expectEqual(@as(u64, 0), masks[k] & ~m);
            }
        }
    }
}
