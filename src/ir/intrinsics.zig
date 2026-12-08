//! The intrinsic registry — the single source of truth for every sx declaration
//! whose implementation lives in the compiler:
//!
//!     @sizeOf :: ($T: Type) -> i64;
//!
//! This table IS, at once: the allow-list (an `@` declaration whose
//! binding key is absent is a load-time diagnostic, never a dlsym or runtime
//! fallback), the signature validator, the lowering-dispatch key, the
//! comptime-VM-dispatch key, and the audit source that `intrinsics.test.zig`
//! checks against the library sources.
//!
//! **Binding key = (module, name).** The declaring module is part of the
//! identity: `@sizeOf` is an intrinsic *because std/core.sx declares it*, not
//! because the name is magic. A same-named declaration in another module is a
//! different function and gets no intrinsic dispatch.
//!
//! **Not in this table** — two categories that are deliberately absent, so that
//! "every entry has a handler, every `@` declaration has an entry" holds
//! with no exemption list:
//!
//!   * Language primitives (`string`, `@Vector`) — resolved by name by the type
//!     system (`type_resolver` / `type_bridge`) like `int` / `bool` / `f64`.
//!     They are declared nowhere and are not call-dispatched.
//!   * Keywords (`cast`, `compile_error`, `__interp_print_frames`,
//!     `__trace_resolve_frame`) — bare names the compiler recognizes without
//!     any declaration.

const std = @import("std");
const types = @import("types.zig");
const TypeId = types.TypeId;

/// How an intrinsic call is dispatched. This describes DISPATCH, not
/// stage-availability — the two are independent. `@mathSqrt` and `@atomicLoad` are
/// both `.lower`. The VM interprets the atomic ops `@atomicLoad` lowers to,
/// and evaluates the `call_builtin` that `@mathSqrt` lowers to.
pub const Mode = enum {
    /// Handled at lowering — folded to a constant, or lowered to IR ops.
    lower,
    /// Serviced only by the comptime VM. (No Stage-1 intrinsic is
    /// evaluate-only; the compiler services in `compiler.sx` / `build.sx` are.)
    evaluate,
    /// Both: a lowering fold for the statically-resolvable case, plus a VM arm
    /// for when the type argument is only known at evaluation time.
    dual,
};

/// Stable intrinsic identity. Order is not significant; the value is never
/// serialized.
pub const Id = enum(u16) {
    // ── std/core.sx — layout ────────────────────────────────────────────────
    @"@sizeOf",
    @"@alignOf",
    // ── std/core.sx — reflection ────────────────────────────────────────────
    @"@typeOf",
    @"@typeName",
    @"@typeInfo",
    @"@pointeeType",
    @"@isFlags",
    @"@errorName",
    @"@errorPayload",
    @"@len",
    @"@field",
    @"@inner",
    @"@typeEq",
    @"@unbox",
    @"@tag",
    @"@variant",
    @"@convert",
    @"@reinterpret",
    @"@anyElement",
    @"@rawAnyData",
    @"@rawMakeAny",
    // ── std/core.sx — the comptime compiler-API readers (evaluate-only) ─────
    @"@rawIntern",
    @"@rawTextOf",
    @"@rawFindType",
    @"@rawTypeKind",
    @"@rawTypeName",
    @"@rawFieldCount",
    @"@rawFieldName",
    @"@rawFieldType",
    @"@rawVariantValue",
    @"@rawPointerTo",
    // ── std/meta.sx ─────────────────────────────────────────────────────────
    @"@rawDeclareType",
    @"@rawRegisterType",
    // ── compiler.sx — the build-pipeline services (evaluate-only) ───────────
    @"@cObjectPaths",
    @"@linkLibraries",
    @"@emitObject",
    @"@link",
    @"@buildFlags",
    // ── build.sx — the BuildOptions surface (evaluate-only) ─────────────────
    @"@buildOptions",
    @"@onBuild",
    // ── std/fs/comptime.sx — the file system of the build host (evaluate-only)
    @"@comptime.fs.open",
    @"@comptime.fs.close",
    @"@comptime.fs.read",
    @"@comptime.fs.write",
    @"@comptime.fs.seek",
    @"@comptime.fs.setLength",
    @"@comptime.fs.modifiedSeconds",
    @"@comptime.fs.access",
    @"@comptime.fs.createDir",
    @"@comptime.fs.deleteFile",
    @"@comptime.fs.deleteDir",
    @"@comptime.fs.rename",
    @"@comptime.fs.setMode",
    @"@comptime.fs.setModifiedSeconds",
    @"@comptime.fs.realPath",
    @"@comptime.fs.symLink",
    @"@comptime.fs.readLink",
    @"@comptime.fs.openDir",
    @"@comptime.fs.readDir",
    @"@comptime.fs.closeDir",
    // ── std/core.sx — the `@comptime` scope: the stage probe, and the memory
    // of the comptime VM (evaluate-only) ─────────────────────────────────────
    @"@comptime.active",
    @"@comptime.malloc",
    @"@comptime.free",
    // ── std/math/scalar.sx ──────────────────────────────────────────────────
    @"@mathSqrt",
    @"@mathAbs",
    @"@mathFloor",
    @"@mathCeil",
    @"@mathTrunc",
    @"@mathRound",
    @"@mathCopySign",
    @"@mathFma",
    @"@mathSin",
    @"@mathCos",
    @"@mathTan",
    @"@mathAsin",
    @"@mathAcos",
    @"@mathAtan",
    @"@mathAtan2",
    @"@mathExp",
    @"@mathExp2",
    @"@mathLog",
    @"@mathLog2",
    @"@mathLog10",
    @"@mathPow",
    // ── std/math/checked.sx ─────────────────────────────────────────────────
    @"@mathAddOverflow",
    @"@mathSubOverflow",
    @"@mathMulOverflow",
    @"@mathSaturatingAdd",
    @"@mathSaturatingSub",
    // ── std/bits.sx ─────────────────────────────────────────────────────────
    @"@bitLeadingZeros",
    @"@bitTrailingZeros",
    @"@bitCountOnes",
    @"@bitByteSwap",
    @"@bitReverse",
    @"@bitRotateLeft",
    @"@bitRotateRight",
    // ── std/simd.sx ─────────────────────────────────────────────────────────
    @"@simdMask",
    @"@simdSplat",
    @"@simdSelect",
    @"@simdMin",
    @"@simdMax",
    @"@simdReduceAdd",
    @"@simdReduceMin",
    @"@simdReduceMax",
    // ── std/atomic.sx ───────────────────────────────────────────────────────
    @"@atomicLoad",
    @"@atomicStore",
    @"@atomicFetchAdd",
    @"@atomicFetchSub",
    @"@atomicFetchAnd",
    @"@atomicFetchOr",
    @"@atomicFetchXor",
    @"@atomicFetchMin",
    @"@atomicFetchMax",
    @"@atomicSwap",
    @"@atomicFence",
    @"@atomicCmpxchg",
    @"@atomicCmpxchgWeak",
    // std/core.sx declares these two; the `@` is part of the name.
    @"@volatileLoad",
    @"@volatileStore",
    @"@error",
    // ── std/core.sx — the trap and the byte-memory operations ──────────────
    @"@trap",
    @"@memcpy",
    @"@memmove",
    @"@memset",
    @"@memcmp",
    @"@vaStart",
    @"@vaArg",
    @"@vaCopy",
    @"@vaEnd",
    @"@envType",
    @"@envOf",
    @"@callPtr",
    // ── std/test.sx ─────────────────────────────────────────────────────────
    @"@tests",
};

pub const Entry = struct {
    id: Id,
    /// Binding key, part 1: the declaring module, as a stdlib-root-relative
    /// source path (matched against the declaration's source file).
    module: []const u8,
    /// Binding key, part 2: the declared name.
    name: []const u8,
    mode: Mode,
    /// Expected parameter count, validated against the declaration at load.
    arity: u8,
    /// The return type, when it is fixed regardless of the arguments.
    ///
    /// `null` means the handler computes it, for one of two reasons: the result
    /// depends on an argument — the math intrinsics return their argument's type
    /// (`f32` in, `f32` out), the atomics return `T`, `@typeInfo` returns the
    /// `TypeInfo` it must look up in the type table — or the result is a type
    /// this field cannot spell, since only a builtin `TypeId` is a comptime
    /// value (`@inner` returns an interned `?any`). Callers that need a type for
    /// a null entry must ask the handler — there is no default to fall back on.
    ret: ?TypeId = null,
};

const core = "modules/std/core.sx";
const mem = "modules/std/mem.sx";
const bits = "modules/std/bits.sx";
const simd = "modules/std/simd.sx";
const meta = "modules/std/meta.sx";
const math_scalar = "modules/std/math/scalar.sx";
const math_checked = "modules/std/math/checked.sx";
const atomic = "modules/std/atomic.sx";
const compiler = "modules/compiler.sx";
const build = "modules/build.sx";
const test_mod = "modules/std/test.sx";
pub const comptime_fs = "modules/std/fs/comptime.sx";

/// The registry. Every `@` declaration in the library appears here
/// exactly once, and every entry has a handler reachable from the dispatch
/// sites keyed by `Id`.
pub const entries = [_]Entry{
    // ── layout: folded to a `const_int` at lowering ─────────────────────────
    .{ .id = .@"@sizeOf", .module = core, .name = "@sizeOf", .mode = .lower, .arity = 1, .ret = .i64 },
    .{ .id = .@"@alignOf", .module = core, .name = "@alignOf", .mode = .lower, .arity = 1, .ret = .i64 },

    // ── reflection: folded at lowering when the type arg is static ──────────
    .{ .id = .@"@typeOf", .module = core, .name = "@typeOf", .mode = .lower, .arity = 1, .ret = .type_value },
    .{ .id = .@"@pointeeType", .module = core, .name = "@pointeeType", .mode = .lower, .arity = 1, .ret = .type_value },
    .{ .id = .@"@isFlags", .module = core, .name = "@isFlags", .mode = .lower, .arity = 1, .ret = .bool },
    .{ .id = .@"@errorName", .module = core, .name = "@errorName", .mode = .lower, .arity = 1, .ret = .string },
    .{ .id = .@"@errorPayload", .module = core, .name = "@errorPayload", .mode = .lower, .arity = 1, .ret = .any },
    .{ .id = .@"@len", .module = core, .name = "@len", .mode = .lower, .arity = 1, .ret = .i64 },
    .{ .id = .@"@field", .module = core, .name = "@field", .mode = .lower, .arity = 2, .ret = null },
    .{ .id = .@"@inner", .module = core, .name = "@inner", .mode = .lower, .arity = 1 },
    .{ .id = .@"@typeEq", .module = core, .name = "@typeEq", .mode = .lower, .arity = 2, .ret = .bool },
    .{ .id = .@"@unbox", .module = core, .name = "@unbox", .mode = .lower, .arity = 2 },
    .{ .id = .@"@tag", .module = core, .name = "@tag", .mode = .lower, .arity = 1 },
    .{ .id = .@"@variant", .module = core, .name = "@variant", .mode = .lower, .arity = 3 },
    .{ .id = .@"@convert", .module = core, .name = "@convert", .mode = .lower, .arity = 3 },
    .{ .id = .@"@reinterpret", .module = core, .name = "@reinterpret", .mode = .lower, .arity = 2 },
    .{ .id = .@"@anyElement", .module = core, .name = "@anyElement", .mode = .lower, .arity = 3, .ret = .any },
    .{ .id = .@"@rawAnyData", .module = core, .name = "@rawAnyData", .mode = .lower, .arity = 1 },
    .{ .id = .@"@rawMakeAny", .module = core, .name = "@rawMakeAny", .mode = .lower, .arity = 2, .ret = .any },

    // ── the comptime compiler-API readers: the VM reads/mints into the string
    // pool and type table. Handles are bare u32 (see core.sx).
    .{ .id = .@"@rawIntern", .module = core, .name = "@rawIntern", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@rawTextOf", .module = core, .name = "@rawTextOf", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@rawFindType", .module = core, .name = "@rawFindType", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@rawTypeKind", .module = core, .name = "@rawTypeKind", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@rawTypeName", .module = core, .name = "@rawTypeName", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@rawFieldCount", .module = core, .name = "@rawFieldCount", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@rawFieldName", .module = core, .name = "@rawFieldName", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@rawFieldType", .module = core, .name = "@rawFieldType", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@rawVariantValue", .module = core, .name = "@rawVariantValue", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@rawPointerTo", .module = core, .name = "@rawPointerTo", .mode = .evaluate, .arity = 1 },

    // ── reflection with a VM arm: the type arg may only be known at eval time
    // (e.g. `args[i]` inside a builder body, carrying a `.type_tag(TypeId)`).
    .{ .id = .@"@typeName", .module = core, .name = "@typeName", .mode = .dual, .arity = 1, .ret = .string },
    .{ .id = .@"@typeInfo", .module = core, .name = "@typeInfo", .mode = .dual, .arity = 1 },

    // ── evaluate-only: the comptime VM services these itself (no lowering, no
    // runtime form). `declare_type` / `register_type` mint into the type table;
    // the compiler.sx set answers from, or acts on, the build state.
    .{ .id = .@"@rawDeclareType", .module = meta, .name = "@rawDeclareType", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@rawRegisterType", .module = meta, .name = "@rawRegisterType", .mode = .evaluate, .arity = 3 },
    .{ .id = .@"@cObjectPaths", .module = compiler, .name = "@cObjectPaths", .mode = .evaluate, .arity = 0 },
    .{ .id = .@"@linkLibraries", .module = compiler, .name = "@linkLibraries", .mode = .evaluate, .arity = 0 },
    .{ .id = .@"@emitObject", .module = compiler, .name = "@emitObject", .mode = .evaluate, .arity = 0 },
    .{ .id = .@"@link", .module = compiler, .name = "@link", .mode = .evaluate, .arity = 6 },
    .{ .id = .@"@buildFlags", .module = compiler, .name = "@buildFlags", .mode = .evaluate, .arity = 0 },

    // ── build.sx: the `@BuildOptions` instance and the build callback registrar.
    .{ .id = .@"@buildOptions", .module = build, .name = "@buildOptions", .mode = .evaluate, .arity = 0 },
    .{ .id = .@"@onBuild", .module = build, .name = "@onBuild", .mode = .evaluate, .arity = 1 },

    // ── std/fs/comptime.sx: the file system of the machine that runs the
    // compiler. The VM services each on the host's libc, so a `@run` of a
    // cross-target build reads and writes the host's files with the host's ABI.
    .{ .id = .@"@comptime.fs.open", .module = comptime_fs, .name = "@comptime.fs.open", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.close", .module = comptime_fs, .name = "@comptime.fs.close", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@comptime.fs.read", .module = comptime_fs, .name = "@comptime.fs.read", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.write", .module = comptime_fs, .name = "@comptime.fs.write", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.seek", .module = comptime_fs, .name = "@comptime.fs.seek", .mode = .evaluate, .arity = 3 },
    .{ .id = .@"@comptime.fs.setLength", .module = comptime_fs, .name = "@comptime.fs.setLength", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.modifiedSeconds", .module = comptime_fs, .name = "@comptime.fs.modifiedSeconds", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@comptime.fs.access", .module = comptime_fs, .name = "@comptime.fs.access", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@comptime.fs.createDir", .module = comptime_fs, .name = "@comptime.fs.createDir", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.deleteFile", .module = comptime_fs, .name = "@comptime.fs.deleteFile", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@comptime.fs.deleteDir", .module = comptime_fs, .name = "@comptime.fs.deleteDir", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@comptime.fs.rename", .module = comptime_fs, .name = "@comptime.fs.rename", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.setMode", .module = comptime_fs, .name = "@comptime.fs.setMode", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.setModifiedSeconds", .module = comptime_fs, .name = "@comptime.fs.setModifiedSeconds", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.realPath", .module = comptime_fs, .name = "@comptime.fs.realPath", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.symLink", .module = comptime_fs, .name = "@comptime.fs.symLink", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.readLink", .module = comptime_fs, .name = "@comptime.fs.readLink", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.openDir", .module = comptime_fs, .name = "@comptime.fs.openDir", .mode = .evaluate, .arity = 1 },
    .{ .id = .@"@comptime.fs.readDir", .module = comptime_fs, .name = "@comptime.fs.readDir", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.fs.closeDir", .module = comptime_fs, .name = "@comptime.fs.closeDir", .mode = .evaluate, .arity = 1 },

    // ── std/core.sx: memory of the comptime VM, for an allocator under `@run`.
    // The `@comptime` scope: a member is named by its path. `active` lowers to
    // the `is_comptime` op, which each backend answers for itself.
    .{ .id = .@"@comptime.active", .module = core, .name = "@comptime.active", .mode = .lower, .arity = 0, .ret = .bool },
    // A block lives until the evaluation ends: `free` releases nothing.
    .{ .id = .@"@comptime.malloc", .module = core, .name = "@comptime.malloc", .mode = .evaluate, .arity = 2 },
    .{ .id = .@"@comptime.free", .module = core, .name = "@comptime.free", .mode = .evaluate, .arity = 1, .ret = .void },

    // ── math: lowered to `call_builtin` ops the LLVM backend maps to hardware
    // LLVM intrinsics (`llvm.sqrt`, `llvm.fabs`, `llvm.abs`, `llvm.floor`,
    // `llvm.ceil`, `llvm.trunc`, `llvm.round`, `llvm.copysign`, `llvm.fma`,
    // `llvm.sin`/`cos`/`exp`/`exp2`/`log`/`log2`/`log10`/`pow`) or C99 libm
    // (`tan`/`asin`/`acos`/`atan`/`atan2`), and the VM evaluates too.
    .{ .id = .@"@mathSqrt", .module = math_scalar, .name = "@mathSqrt", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathAbs", .module = math_scalar, .name = "@mathAbs", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathFloor", .module = math_scalar, .name = "@mathFloor", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathCeil", .module = math_scalar, .name = "@mathCeil", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathTrunc", .module = math_scalar, .name = "@mathTrunc", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathRound", .module = math_scalar, .name = "@mathRound", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathCopySign", .module = math_scalar, .name = "@mathCopySign", .mode = .lower, .arity = 2 },
    .{ .id = .@"@mathFma", .module = math_scalar, .name = "@mathFma", .mode = .lower, .arity = 3 },
    .{ .id = .@"@mathSin", .module = math_scalar, .name = "@mathSin", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathCos", .module = math_scalar, .name = "@mathCos", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathTan", .module = math_scalar, .name = "@mathTan", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathAsin", .module = math_scalar, .name = "@mathAsin", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathAcos", .module = math_scalar, .name = "@mathAcos", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathAtan", .module = math_scalar, .name = "@mathAtan", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathAtan2", .module = math_scalar, .name = "@mathAtan2", .mode = .lower, .arity = 2 },
    .{ .id = .@"@mathExp", .module = math_scalar, .name = "@mathExp", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathExp2", .module = math_scalar, .name = "@mathExp2", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathLog", .module = math_scalar, .name = "@mathLog", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathLog2", .module = math_scalar, .name = "@mathLog2", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathLog10", .module = math_scalar, .name = "@mathLog10", .mode = .lower, .arity = 1 },
    .{ .id = .@"@mathPow", .module = math_scalar, .name = "@mathPow", .mode = .lower, .arity = 2 },
    .{ .id = .@"@mathAddOverflow", .module = math_checked, .name = "@mathAddOverflow", .mode = .lower, .arity = 2 },
    .{ .id = .@"@mathSubOverflow", .module = math_checked, .name = "@mathSubOverflow", .mode = .lower, .arity = 2 },
    .{ .id = .@"@mathMulOverflow", .module = math_checked, .name = "@mathMulOverflow", .mode = .lower, .arity = 2 },
    .{ .id = .@"@mathSaturatingAdd", .module = math_checked, .name = "@mathSaturatingAdd", .mode = .lower, .arity = 2 },
    .{ .id = .@"@mathSaturatingSub", .module = math_checked, .name = "@mathSaturatingSub", .mode = .lower, .arity = 2 },

    // ── bits: lowered to `call_builtin` ops the LLVM backend maps to
    // `llvm.ctlz` / `llvm.cttz` / `llvm.ctpop` / `llvm.bswap` /
    // `llvm.bitreverse` / `llvm.fshl` / `llvm.fshr`, and the VM evaluates too.
    .{ .id = .@"@bitLeadingZeros", .module = bits, .name = "@bitLeadingZeros", .mode = .lower, .arity = 1, .ret = .i64 },
    .{ .id = .@"@bitTrailingZeros", .module = bits, .name = "@bitTrailingZeros", .mode = .lower, .arity = 1, .ret = .i64 },
    .{ .id = .@"@bitCountOnes", .module = bits, .name = "@bitCountOnes", .mode = .lower, .arity = 1, .ret = .i64 },
    .{ .id = .@"@bitByteSwap", .module = bits, .name = "@bitByteSwap", .mode = .lower, .arity = 1 },
    .{ .id = .@"@bitReverse", .module = bits, .name = "@bitReverse", .mode = .lower, .arity = 1 },
    .{ .id = .@"@bitRotateLeft", .module = bits, .name = "@bitRotateLeft", .mode = .lower, .arity = 2 },
    .{ .id = .@"@bitRotateRight", .module = bits, .name = "@bitRotateRight", .mode = .lower, .arity = 2 },

    // ── simd: vector mask, splat, select, lane min/max, and horizontal reductions.
    .{ .id = .@"@simdMask", .module = simd, .name = "@simdMask", .mode = .lower, .arity = 1 },
    .{ .id = .@"@simdSplat", .module = simd, .name = "@simdSplat", .mode = .lower, .arity = 2 },
    .{ .id = .@"@simdSelect", .module = simd, .name = "@simdSelect", .mode = .lower, .arity = 3 },
    .{ .id = .@"@simdMin", .module = simd, .name = "@simdMin", .mode = .lower, .arity = 2 },
    .{ .id = .@"@simdMax", .module = simd, .name = "@simdMax", .mode = .lower, .arity = 2 },
    .{ .id = .@"@simdReduceAdd", .module = simd, .name = "@simdReduceAdd", .mode = .lower, .arity = 1 },
    .{ .id = .@"@simdReduceMin", .module = simd, .name = "@simdReduceMin", .mode = .lower, .arity = 1 },
    .{ .id = .@"@simdReduceMax", .module = simd, .name = "@simdReduceMax", .mode = .lower, .arity = 1 },

    // ── atomics: lowered to dedicated atomic IR ops. `.lower`, yet they DO
    // evaluate at comptime — the VM interprets the ops they lower to.
    .{ .id = .@"@atomicLoad", .module = atomic, .name = "@atomicLoad", .mode = .lower, .arity = 3 },
    .{ .id = .@"@atomicStore", .module = atomic, .name = "@atomicStore", .mode = .lower, .arity = 4 },
    .{ .id = .@"@atomicFetchAdd", .module = atomic, .name = "@atomicFetchAdd", .mode = .lower, .arity = 4 },
    .{ .id = .@"@atomicFetchSub", .module = atomic, .name = "@atomicFetchSub", .mode = .lower, .arity = 4 },
    .{ .id = .@"@atomicFetchAnd", .module = atomic, .name = "@atomicFetchAnd", .mode = .lower, .arity = 4 },
    .{ .id = .@"@atomicFetchOr", .module = atomic, .name = "@atomicFetchOr", .mode = .lower, .arity = 4 },
    .{ .id = .@"@atomicFetchXor", .module = atomic, .name = "@atomicFetchXor", .mode = .lower, .arity = 4 },
    .{ .id = .@"@atomicFetchMin", .module = atomic, .name = "@atomicFetchMin", .mode = .lower, .arity = 4 },
    .{ .id = .@"@atomicFetchMax", .module = atomic, .name = "@atomicFetchMax", .mode = .lower, .arity = 4 },
    .{ .id = .@"@atomicSwap", .module = atomic, .name = "@atomicSwap", .mode = .lower, .arity = 4 },
    .{ .id = .@"@atomicFence", .module = atomic, .name = "@atomicFence", .mode = .lower, .arity = 1 },
    .{ .id = .@"@atomicCmpxchg", .module = atomic, .name = "@atomicCmpxchg", .mode = .lower, .arity = 6 },
    .{ .id = .@"@atomicCmpxchgWeak", .module = atomic, .name = "@atomicCmpxchgWeak", .mode = .lower, .arity = 6 },

    // Lowered to the volatile load/store IR ops. The access is non-atomic and
    // carries no ordering, so — like the atomics — the VM interprets it
    // directly and `@run` sees an ordinary access. The `@` is part of the name:
    // these are compiler-maintained contracts (contracts.zig) as well as
    // intrinsics.
    .{ .id = .@"@volatileLoad", .module = mem, .name = "@volatileLoad", .mode = .lower, .arity = 2 },
    .{ .id = .@"@volatileStore", .module = mem, .name = "@volatileStore", .mode = .lower, .arity = 3 },

    // The persist primitives. `@envType` folds to a type, so it also answers
    // in a type-argument slot; `@envOf` carries its argument's env through at
    // that type, and `@callPtr` resolves — or synthesizes — the trampoline.
    .{ .id = .@"@envType", .module = core, .name = "@envType", .mode = .lower, .arity = 1, .ret = .type_value },
    .{ .id = .@"@envOf", .module = core, .name = "@envOf", .mode = .lower, .arity = 1 },
    .{ .id = .@"@callPtr", .module = core, .name = "@callPtr", .mode = .lower, .arity = 1 },

    .{ .id = .@"@error", .module = core, .name = "@error", .mode = .lower, .arity = 2 },

    // Lowered to `call_builtin` ops: `@trap` to `llvm.trap` and `unreachable`,
    // the copy and fill forms to `llvm.memcpy` / `llvm.memmove` / `llvm.memset`
    // at the target size type, `@memcmp` to a libc `memcmp` call. The `len`
    // operand keeps its own integer type, so a call monomorphizes nothing. The
    // VM evaluates all five.
    .{ .id = .@"@trap", .module = core, .name = "@trap", .mode = .lower, .arity = 0, .ret = .noreturn },
    .{ .id = .@"@memcpy", .module = core, .name = "@memcpy", .mode = .lower, .arity = 3, .ret = .void },
    .{ .id = .@"@memmove", .module = core, .name = "@memmove", .mode = .lower, .arity = 3, .ret = .void },
    .{ .id = .@"@memset", .module = core, .name = "@memset", .mode = .lower, .arity = 3, .ret = .void },
    .{ .id = .@"@memcmp", .module = core, .name = "@memcmp", .mode = .lower, .arity = 3, .ret = .i32 },

    // Lowered to the four cursor IR ops. A cursor walks arguments a real call
    // frame delivered, so there is no VM arm: `@run` over one bails loudly
    // rather than inventing a frame to read.
    .{ .id = .@"@vaStart", .module = core, .name = "@vaStart", .mode = .lower, .arity = 1, .ret = .void },
    .{ .id = .@"@vaArg", .module = core, .name = "@vaArg", .mode = .lower, .arity = 2 },
    .{ .id = .@"@vaCopy", .module = core, .name = "@vaCopy", .mode = .lower, .arity = 2, .ret = .void },
    .{ .id = .@"@vaEnd", .module = core, .name = "@vaEnd", .mode = .lower, .arity = 1, .ret = .void },

    // Test runner table: returns `[]@TestEntry` of active tests in test mode
    // (empty slice outside test mode).
    .{ .id = .@"@tests", .module = test_mod, .name = "@tests", .mode = .lower, .arity = 0 },
};

/// Look up an intrinsic by its declared name. `source_file` is the declaration's
/// source path; when non-null it must match the entry's module (the binding key
/// is (module, name), not the bare name).
///
/// Returns null when the name is not a registered intrinsic — callers surface
/// that as a diagnostic against the declaration span, never a fallback.
pub fn find(name: []const u8, source_file: ?[]const u8) ?*const Entry {
    for (&entries) |*e| {
        if (!std.mem.eql(u8, e.name, name)) continue;
        if (source_file) |sf| if (!std.mem.endsWith(u8, sf, e.module)) continue;
        return e;
    }
    return null;
}

/// Dispatch key for a CALL SITE: the declared name alone. Sound because intrinsic
/// names are globally unique across the registry (asserted by
/// `intrinsics.test.zig`), and because the (module, name) binding key was already
/// enforced at the declaration — a `@sizeOf` reaching a call site is std/core.sx's
/// `@sizeOf` or it never got declared.
///
/// Returns null for any name that is not a registered intrinsic, including the
/// bare names the compiler recognizes without a declaration (`cast`,
/// `compile_error`, …). Those are keywords, handled by their own recognizers.
pub fn findByName(name: []const u8) ?Id {
    for (&entries) |*e| {
        if (std.mem.eql(u8, e.name, name)) return e.id;
    }
    return null;
}

/// Look up by stable id. Total — every `Id` has an entry (enforced by
/// `intrinsics.test.zig`).
pub fn byId(id: Id) *const Entry {
    for (&entries) |*e| {
        if (e.id == id) return e;
    }
    unreachable; // an Id with no entry is a registry bug, caught by the tests
}
