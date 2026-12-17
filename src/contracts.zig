//! The `@` namespace: compiler-maintained language contracts that stdlib
//! DECLARES in ordinary, reviewable source.
//!
//! An `@` name is not a keyword and carries no privilege — the sigil marks a
//! declaration whose shape is a compiler contract, so changing its fields is a
//! coordinated compiler + stdlib revision. Which `@` names exist and which
//! module owns each is this registry, and the compiler recognizes a contract by
//! that (module, name) identity rather than by a name-and-field-shape test a
//! lookalike could satisfy.
//!
//! The `@` namespace holds two classes, both registered here so one lookup
//! answers for either:
//!
//!   - `.declared` — stdlib owns the canonical declaration, and the compiler
//!     recognizes it by (module, name) identity plus, for a struct, its field
//!     shape. `@SourceSite`, `@BuildSink`, `@BuildShape`, `@VaList`,
//!     `@volatileLoad`, `@volatileStore`, `@comptime.malloc`, `@panic`, the `@va`
//!     cursor operations.
//!   - `.compiler_formed` — the compiler FORMS the type; there is no
//!     declaration anywhere, so declaring the name is an error wherever it
//!     appears. `@Init` and `@BuildBlock` are constraints, so both are
//!     `bound_only`: they are written as a generic bound on the parameter
//!     (`$I/@Init(T)`, `$B/@BuildBlock(P)`), never as its type. `@Vector`,
//!     `@Array` and `@int` are type constructors, written wherever a type is.
//!     `@Slice` is both: the declared ABI view (nullary) and the type
//!     constructor `@Slice(T, Len)`.

const std = @import("std");
const imports = @import("imports.zig");

pub const Kind = enum { declared, compiler_formed };

pub const Contract = struct {
    /// The declared name, `@` included.
    name: []const u8,
    kind: Kind = .declared,
    /// The module that owns the canonical declaration, as an import path
    /// suffix (matched against the declaring file). Empty when
    /// `kind == .compiler_formed`.
    module: []const u8 = "",
    /// The shape the compiler depends on, in declaration order. Empty for a
    /// contract that is not a struct.
    fields: []const Field = &.{},
    /// How a formed name or type constructor is SPELLED in a diagnostic — the
    /// bare name would read as an incomplete type. Empty for a contract whose
    /// bare name IS its whole spelling.
    spelling: []const u8 = "",
    /// A contract that is only ever a generic BOUND head: it names a
    /// constraint, so no position — parameter annotation included — may write
    /// it as a type. Its implementors are minted per formation site and are not
    /// spellable.
    bound_only: bool = false,
    /// The bound this contract is written as, when `bound_only`.
    bound_spelling: []const u8 = "",
};

/// One field of a contract's required shape, in declaration order.
pub const Field = struct {
    name: []const u8,
    /// The type as SPELLED in the declaration, a named type's `type_expr`
    /// spelling included: the spelling is the whole check.
    type_name: []const u8,
};

pub const entries = [_]Contract{
    .{
        .name = "@SourceSite",
        .module = "modules/std/core.sx",
        .fields = &.{
            .{ .name = "file", .type_name = "string" },
            .{ .name = "declaration", .type_name = "string" },
            .{ .name = "line", .type_name = "i32" },
            .{ .name = "column", .type_name = "i32" },
            .{ .name = "ordinal", .type_name = "u64" },
            .{ .name = "id", .type_name = "u64" },
        },
    },
    // The build contracts. `@BuildSink` is a protocol, so it has no field
    // shape; `@BuildShape` is a fact record the compiler synthesizes values of.
    .{ .name = "@BuildSink", .module = "modules/fluent.sx" },
    .{
        .name = "@BuildShape",
        .module = "modules/fluent.sx",
        .fields = &.{
            .{ .name = "staticExpressions", .type_name = "i32" },
            .{ .name = "dynamicRegions", .type_name = "i32" },
            .{ .name = "knownBytes", .type_name = "?i64" },
            .{ .name = "maxAlignment", .type_name = "i64" },
        },
    },
    // The C-variadic cursor. Its declared shape is empty and stays empty: the
    // storage a target needs is substituted at registration, so a field row here
    // would pin words no source can spell.
    .{ .name = "@VaList", .module = "modules/std/core.sx" },
    // Functions, so no field shape; their signature and lowering are the
    // intrinsic registry's (src/ir/intrinsics.zig).
    .{ .name = "@pointeeType", .module = "modules/std/core.sx" },
    .{ .name = "@isFlags", .module = "modules/std/core.sx" },
    .{ .name = "@anyElement", .module = "modules/std/core.sx" },
    .{ .name = "@rawAnyData", .module = "modules/std/core.sx" },
    .{ .name = "@rawMakeAny", .module = "modules/std/core.sx" },
    .{ .name = "@atomicLoad", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicStore", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicFetchAdd", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicFetchSub", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicFetchAnd", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicFetchOr", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicFetchXor", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicFetchMin", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicFetchMax", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicSwap", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicFence", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicCmpxchg", .module = "modules/std/atomic.sx" },
    .{ .name = "@atomicCmpxchgWeak", .module = "modules/std/atomic.sx" },
    .{ .name = "@rawIntern", .module = "modules/std/core.sx" },
    .{ .name = "@rawTextOf", .module = "modules/std/core.sx" },
    .{ .name = "@rawFindType", .module = "modules/std/core.sx" },
    .{ .name = "@rawTypeKind", .module = "modules/std/core.sx" },
    .{ .name = "@rawTypeName", .module = "modules/std/core.sx" },
    .{ .name = "@rawFieldCount", .module = "modules/std/core.sx" },
    .{ .name = "@rawFieldName", .module = "modules/std/core.sx" },
    .{ .name = "@rawFieldType", .module = "modules/std/core.sx" },
    .{ .name = "@rawVariantValue", .module = "modules/std/core.sx" },
    .{ .name = "@rawPointerTo", .module = "modules/std/core.sx" },
    .{ .name = "@rawDeclareType", .module = "modules/std/meta.sx" },
    .{ .name = "@rawRegisterType", .module = "modules/std/meta.sx" },
    .{ .name = "@cObjectPaths", .module = "modules/compiler.sx" },
    .{ .name = "@linkLibraries", .module = "modules/compiler.sx" },
    .{ .name = "@emitObject", .module = "modules/compiler.sx" },
    .{ .name = "@link", .module = "modules/compiler.sx" },
    .{ .name = "@buildFlags", .module = "modules/compiler.sx" },
    // Members of the `@comptime` scope, named by their path in it.
    .{ .name = "@comptime.active", .module = "modules/std/core.sx" },
    .{ .name = "@comptime.malloc", .module = "modules/std/core.sx" },
    .{ .name = "@comptime.free", .module = "modules/std/core.sx" },
    .{ .name = "@comptime.fs.open", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.close", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.read", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.write", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.seek", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.setLength", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.modifiedSeconds", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.access", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.createDir", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.deleteFile", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.deleteDir", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.rename", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.setMode", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.setModifiedSeconds", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.realPath", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.symLink", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.readLink", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.openDir", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.readDir", .module = "modules/std/fs/comptime.sx" },
    .{ .name = "@comptime.fs.closeDir", .module = "modules/std/fs/comptime.sx" },
    // The build state: the compiler snapshots and materializes the instance
    // by this field order, and the driver reads / writes fields by name.
    .{
        .name = "@BuildOptions",
        .module = "modules/build.sx",
        .fields = &.{
            .{ .name = "linkFlags", .type_name = "List(string)" },
            .{ .name = "frameworks", .type_name = "List(string)" },
            .{ .name = "assetDirs", .type_name = "List(AssetDir)" },
            .{ .name = "outputPath", .type_name = "string" },
            .{ .name = "wasmShell", .type_name = "string" },
            .{ .name = "linkerScript", .type_name = "?string" },
            .{ .name = "entry", .type_name = "?string" },
            .{ .name = "mainDir", .type_name = "string" },
            .{ .name = "binaryPath", .type_name = "string" },
            .{ .name = "bundlePath", .type_name = "string" },
            .{ .name = "bundleId", .type_name = "string" },
            .{ .name = "icon", .type_name = "?string" },
            .{ .name = "appVersion", .type_name = "?string" },
            .{ .name = "buildNumber", .type_name = "?string" },
            .{ .name = "usesNonExemptEncryption", .type_name = "?bool" },
            .{ .name = "codesignIdentity", .type_name = "string" },
            .{ .name = "provisioningProfile", .type_name = "string" },
            .{ .name = "targetTriple", .type_name = "string" },
            .{ .name = "targetFrameworks", .type_name = "List(string)" },
            .{ .name = "targetFrameworkPaths", .type_name = "List(string)" },
            .{ .name = "manifestPath", .type_name = "string" },
            .{ .name = "keystorePath", .type_name = "string" },
            .{ .name = "androidSigningKey", .type_name = "?AndroidSigningKey" },
            .{ .name = "androidLabel", .type_name = "?string" },
            .{ .name = "androidTheme", .type_name = "?string" },
            .{ .name = "androidMinSdk", .type_name = "?i64" },
            .{ .name = "androidTargetSdk", .type_name = "?i64" },
            .{ .name = "urlSchemes", .type_name = "List(string)" },
            .{ .name = "linkDomains", .type_name = "List(string)" },
            .{ .name = "backgroundFetch", .type_name = "bool" },
            .{ .name = "pushNotifications", .type_name = "bool" },
            .{ .name = "iosDeviceFamilies", .type_name = "IosDeviceFamilies" },
            .{ .name = "iphoneOrientations", .type_name = "?IosOrientations" },
            .{ .name = "microphoneUsage", .type_name = "?string" },
            .{ .name = "speechRecognitionUsage", .type_name = "?string" },
            .{ .name = "androidPermissions", .type_name = "List(string)" },
            .{ .name = "androidReceivers", .type_name = "List(AndroidReceiver)" },
            .{ .name = "jniClassRuntimePaths", .type_name = "List(string)" },
            .{ .name = "jniClassJavaSources", .type_name = "List(string)" },
            .{ .name = "jniClassSuperclasses", .type_name = "List(string)" },
            .{ .name = "jniMainRuntimePaths", .type_name = "List(string)" },
        },
    },
    .{ .name = "@buildOptions", .module = "modules/build.sx" },
    .{ .name = "@onBuild", .module = "modules/build.sx" },
    .{ .name = "@volatileLoad", .module = "modules/std/mem.sx" },
    .{ .name = "@volatileStore", .module = "modules/std/mem.sx" },
    .{ .name = "@sizeOf", .module = "modules/std/core.sx" },
    .{ .name = "@alignOf", .module = "modules/std/core.sx" },
    .{ .name = "@typeOf", .module = "modules/std/core.sx" },
    .{ .name = "@typeName", .module = "modules/std/core.sx" },
    .{ .name = "@typeInfo", .module = "modules/std/core.sx" },
    .{ .name = "@errorName", .module = "modules/std/core.sx" },
    .{ .name = "@errorPayload", .module = "modules/std/core.sx" },
    .{ .name = "@len", .module = "modules/std/core.sx" },
    .{ .name = "@field", .module = "modules/std/core.sx" },
    .{ .name = "@inner", .module = "modules/std/core.sx" },
    .{ .name = "@typeEq", .module = "modules/std/core.sx" },
    .{ .name = "@unbox", .module = "modules/std/core.sx" },
    .{ .name = "@tag", .module = "modules/std/core.sx" },
    .{ .name = "@variant", .module = "modules/std/core.sx" },
    .{ .name = "@convert", .module = "modules/std/core.sx" },
    .{ .name = "@reinterpret", .module = "modules/std/core.sx" },
    .{ .name = "@trap", .module = "modules/std/core.sx" },
    .{ .name = "@memcpy", .module = "modules/std/core.sx" },
    .{ .name = "@memmove", .module = "modules/std/core.sx" },
    .{ .name = "@memset", .module = "modules/std/core.sx" },
    .{ .name = "@memcmp", .module = "modules/std/core.sx" },
    .{ .name = "@vaStart", .module = "modules/std/core.sx" },
    .{ .name = "@vaArg", .module = "modules/std/core.sx" },
    .{ .name = "@vaCopy", .module = "modules/std/core.sx" },
    .{ .name = "@vaEnd", .module = "modules/std/core.sx" },
    // The persist primitives `closure` is written over.
    .{ .name = "@envType", .module = "modules/std/core.sx" },
    .{ .name = "@envOf", .module = "modules/std/core.sx" },
    .{ .name = "@callPtr", .module = "modules/std/core.sx" },
    // An sx body, not an intrinsic: the registry entry is what gives stdlib
    // sole authorship of the name and lets any module reach it.
    .{ .name = "@panic", .module = "modules/std/core.sx" },
    .{ .name = "@error", .module = "modules/std/core.sx" },
    .{ .name = "@assert", .module = "modules/std/core.sx" },
    .{ .name = "@mathSqrt", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathAbs", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathFloor", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathCeil", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathTrunc", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathRound", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathCopySign", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathFma", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathSin", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathCos", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathTan", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathAsin", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathAcos", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathAtan", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathAtan2", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathExp", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathExp2", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathLog", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathLog2", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathLog10", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathPow", .module = "modules/std/math/scalar.sx" },
    .{ .name = "@mathAddOverflow", .module = "modules/std/math/checked.sx" },
    .{ .name = "@mathSubOverflow", .module = "modules/std/math/checked.sx" },
    .{ .name = "@mathMulOverflow", .module = "modules/std/math/checked.sx" },
    .{ .name = "@mathSaturatingAdd", .module = "modules/std/math/checked.sx" },
    .{ .name = "@mathSaturatingSub", .module = "modules/std/math/checked.sx" },
    .{ .name = "@bitLeadingZeros", .module = "modules/std/bits.sx" },
    .{ .name = "@bitTrailingZeros", .module = "modules/std/bits.sx" },
    .{ .name = "@bitCountOnes", .module = "modules/std/bits.sx" },
    .{ .name = "@bitByteSwap", .module = "modules/std/bits.sx" },
    .{ .name = "@bitReverse", .module = "modules/std/bits.sx" },
    .{ .name = "@bitRotateLeft", .module = "modules/std/bits.sx" },
    .{ .name = "@bitRotateRight", .module = "modules/std/bits.sx" },
    .{ .name = "@simdMask", .module = "modules/std/simd.sx" },
    .{ .name = "@simdSplat", .module = "modules/std/simd.sx" },
    .{ .name = "@simdSelect", .module = "modules/std/simd.sx" },
    .{ .name = "@simdMin", .module = "modules/std/simd.sx" },
    .{ .name = "@simdMax", .module = "modules/std/simd.sx" },
    .{ .name = "@simdReduceAdd", .module = "modules/std/simd.sx" },
    .{ .name = "@simdReduceMin", .module = "modules/std/simd.sx" },
    .{ .name = "@simdReduceMax", .module = "modules/std/simd.sx" },
    // Fat-value ABI views. Nullary `@Slice` is this declared struct; `@Slice(T, Len)`
    // is still the type constructor (`isTypeConstructor`).
    .{
        .name = "@Slice",
        .module = "modules/std/core.sx",
        .spelling = "@Slice(T, Len)",
        .fields = &.{
            .{ .name = "ptr", .type_name = "[*]u8" },
            .{ .name = "len", .type_name = "i64" },
        },
    },
    .{
        .name = "@Closure",
        .module = "modules/std/core.sx",
        .fields = &.{
            .{ .name = "fnPtr", .type_name = "*void" },
            .{ .name = "env", .type_name = "*void" },
        },
    },
    .{
        .name = "@Interface",
        .module = "modules/std/core.sx",
        .fields = &.{
            .{ .name = "ctx", .type_name = "*void" },
            .{ .name = "typeId", .type_name = "Type" },
        },
    },
    .{
        .name = "@Any",
        .module = "modules/std/core.sx",
        .fields = &.{
            .{ .name = "data", .type_name = "*void" },
            .{ .name = "typeId", .type_name = "Type" },
        },
    },
    // The target facts. Stdlib declares the TYPE; the compiler injects the one
    // value of it, under this same name, from the build's target.
    .{
        .name = "@host",
        .module = "modules/std/target.sx",
        .fields = &.{
            .{ .name = "os", .type_name = "OperatingSystem" },
            .{ .name = "arch", .type_name = "Architecture" },
            .{ .name = "pointerSize", .type_name = "i64" },
            .{ .name = "isSimulator", .type_name = "bool" },
            .{ .name = "errorTraces", .type_name = "bool" },
            .{ .name = "isTest", .type_name = "bool" },
            .{ .name = "safety", .type_name = "bool" },
            .{ .name = "cpu", .type_name = "CpuFeatures" },
        },
    },
    // The test runner contracts: `@TestEntry` is one registered `@test(...)`
    // case and `@tests()` returns the slice of entries compiled into the
    // test binary.
    .{
        .name = "@TestEntry",
        .module = "modules/std/test.sx",
        .fields = &.{
            .{ .name = "name", .type_name = "string" },
            .{ .name = "scope", .type_name = "string" },
            .{ .name = "file", .type_name = "string" },
            .{ .name = "line", .type_name = "i32" },
            .{ .name = "stage", .type_name = "TestStage" },
            .{ .name = "checkLeaks", .type_name = "bool" },
            .{ .name = "serial", .type_name = "bool" },
            .{ .name = "skip", .type_name = "?string" },
            .{ .name = "fnPtr", .type_name = "?TestFn" },
        },
    },
    .{ .name = "@tests", .module = "modules/std/test.sx" },
    // Formed, never declared.
    .{
        .name = "@Init",
        .kind = .compiler_formed,
        .spelling = "@Init(T)",
        .bound_only = true,
        .bound_spelling = "$I/@Init(T)",
    },
    .{
        .name = "@BuildBlock",
        .kind = .compiler_formed,
        .spelling = "@BuildBlock(P)",
        .bound_only = true,
        .bound_spelling = "$B/@BuildBlock(P)",
    },
    .{
        .name = "@Vector",
        .kind = .compiler_formed,
        .spelling = "@Vector(N, T)",
    },
    .{
        .name = "@Array",
        .kind = .compiler_formed,
        .spelling = "@Array(N, T)",
    },
    .{
        .name = "@int",
        .kind = .compiler_formed,
        .spelling = "@int(N, .signed)",
    },
};

/// The bound whose type argument the compiler INFERS from the argument an
/// initializer is formed from, so a binder written inside it (`$I/@Init($T)`)
/// is one of the declaration's type parameters.
pub const init_bound = "@Init";

/// The bound naming the trailing-block contract.
pub const build_block_bound = "@BuildBlock";

/// The SIMD type constructor: `@Vector(N, T)` is N lanes of T.
pub const vector_head = "@Vector";

/// The named array type constructor: `@Array(N, T)` is `[N]T`.
pub const array_head = "@Array";

/// The slice type constructor: `@Slice(T, Len)` is a fat pointer `{ptr, Len}`.
/// `@Slice(T, i64)` is `[]T`.
pub const slice_head = "@Slice";

/// The integer type constructor: `@int(N, .signed)` / `@int(N, .unsigned)` is
/// an N-bit integer, N in 1..=64. `@int(8, .signed)` IS `i8`.
pub const int_head = "@int";

/// True for a compiler-formed head that CONSTRUCTS a type from its arguments.
pub fn isTypeConstructor(name: []const u8) bool {
    return std.mem.eql(u8, name, vector_head) or
        std.mem.eql(u8, name, array_head) or
        std.mem.eql(u8, name, slice_head) or
        std.mem.eql(u8, name, int_head);
}

/// How many arguments every compiler-formed type constructor takes.
pub const constructor_arity = 2;

/// True when argument `i` of the type constructor `name` is a TYPE rather than
/// a compile-time value. `@Slice(T, Len)` takes types throughout,
/// `@Vector(N, T)` / `@Array(N, T)` a count then a type, and `@int(N, .signed)`
/// a width then a signedness choice — no type at all.
pub fn takesTypeArg(name: []const u8, i: usize) bool {
    if (std.mem.eql(u8, name, int_head)) return false;
    if (std.mem.eql(u8, name, slice_head)) return true;
    return i == 1;
}

/// The two open-set DECLARATION heads. A third class of `@` name: neither a
/// stdlib-declared contract nor a formed type, but a declaration form —
/// `P :: @OpenSet(.{…}) { … }` declares the set, `V :: @OpenVariant(P) { … }`
/// declares a member of it.
pub const open_set_head = "@OpenSet";
pub const open_variant_head = "@OpenVariant";
pub const test_head = "@test";

pub const jni_class_head = "@JniClass";
pub const jni_interface_head = "@JniInterface";
pub const jni_call_head = "@JniCall";
pub const jni_static_call_head = "@JniStaticCall";
pub const jni_method_head = "@JniMethod";
pub const objc_class_head = "@ObjcClass";
pub const objc_protocol_head = "@ObjcProtocol";
pub const objc_property_head = "@ObjcProperty";
pub const objc_method_head = "@ObjcMethod";
pub const objc_call_head = "@ObjcCall";
pub const swift_class_head = "@SwiftClass";
pub const swift_struct_head = "@SwiftStruct";
pub const swift_protocol_head = "@SwiftProtocol";

/// True for a name the compiler FORMS. `parseCompilerFormedType` is its only
/// producer, so these names never reach a declaration or a value.
pub fn isCompilerFormed(name: []const u8) bool {
    const c = find(name) orelse return false;
    return c.kind == .compiler_formed;
}

/// True for a contract that is only ever a generic BOUND head — it names no
/// type and no value, so neither a type position nor an expression admits it.
pub fn isBoundOnly(name: []const u8) bool {
    const c = find(name) orelse return false;
    return c.bound_only;
}

/// Every compiler-formed spelling, joined for the diagnostic that lists them.
pub fn compilerFormedList(alloc: std.mem.Allocator) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    var n: usize = 0;
    for (entries) |e| {
        if (e.kind != .compiler_formed) continue;
        if (n > 0) try out.appendSlice(alloc, if (n + 1 == compilerFormedCount()) " and " else ", ");
        try out.print(alloc, "'{s}'", .{e.spelling});
        n += 1;
    }
    return out.toOwnedSlice(alloc);
}

pub fn compilerFormedCount() usize {
    var n: usize = 0;
    for (entries) |e| {
        if (e.kind == .compiler_formed) n += 1;
    }
    return n;
}

pub fn find(name: []const u8) ?Contract {
    for (entries) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    return null;
}

/// The path a stdlib root would give `module`.
pub fn candidatePath(allocator: std.mem.Allocator, root: []const u8, module: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, module });
}

/// True when `file` IS the canonical declaration of `contract` — the module
/// resolved from a library root, compared by identity on disk.
///
/// A path-suffix test would not do: `my/modules/std/core.sx` ends with the
/// module path, and a project-local `modules/std/core.sx` wins cwd-first
/// import resolution, so either would pass a spelling comparison while being
/// a different file. `stdlib_roots` is what the compiler actually searched, so
/// no root means no provable origin and nothing matches.
pub fn declaredIn(
    allocator: std.mem.Allocator,
    contract: Contract,
    file: ?[]const u8,
    stdlib_roots: []const []const u8,
) bool {
    const f = file orelse return false;
    for (stdlib_roots) |root| {
        const candidate = candidatePath(allocator, root, contract.module) catch continue;
        defer allocator.free(candidate);
        if (imports.sameFileIdentity(allocator, f, candidate)) return true;
    }
    return false;
}

/// The answers of `declaredIn` for the declarations of one check. Each
/// candidate path of a module and each declaring file is stat'ed once: a check
/// asks about one file for many contracts, and about one contract for many
/// files.
pub const Owners = struct {
    allocator: std.mem.Allocator,
    stdlib_roots: []const []const u8,
    /// The identity of `<root>/<module>` for each root, by module.
    modules: std.StringHashMapUnmanaged([]const ?imports.FileIdentity) = .empty,
    files: std.StringHashMapUnmanaged(?imports.FileIdentity) = .empty,

    /// The paths given to `declares` are borrowed until `deinit`.
    pub fn init(allocator: std.mem.Allocator, stdlib_roots: []const []const u8) Owners {
        return .{ .allocator = allocator, .stdlib_roots = stdlib_roots };
    }

    pub fn deinit(self: *Owners) void {
        var it = self.modules.valueIterator();
        while (it.next()) |ids| self.allocator.free(ids.*);
        self.modules.deinit(self.allocator);
        self.files.deinit(self.allocator);
    }

    /// `declaredIn(contract, file, stdlib_roots)`.
    pub fn declares(self: *Owners, contract: Contract, file: ?[]const u8) bool {
        const f = file orelse return false;
        const file_gop = self.files.getOrPut(self.allocator, f) catch @panic("out of memory");
        if (!file_gop.found_existing) file_gop.value_ptr.* = imports.fileIdentity(self.allocator, f);
        const own = file_gop.value_ptr.* orelse return false;
        const module_gop = self.modules.getOrPut(self.allocator, contract.module) catch @panic("out of memory");
        if (!module_gop.found_existing) {
            const ids = self.allocator.alloc(?imports.FileIdentity, self.stdlib_roots.len) catch @panic("out of memory");
            for (ids, self.stdlib_roots) |*id, root| {
                const candidate = candidatePath(self.allocator, root, contract.module) catch @panic("out of memory");
                defer self.allocator.free(candidate);
                id.* = imports.fileIdentity(self.allocator, candidate);
            }
            module_gop.value_ptr.* = ids;
        }
        for (module_gop.value_ptr.*) |candidate| {
            if (candidate) |id| if (std.meta.eql(id, own)) return true;
        }
        return false;
    }
};

pub fn isAtName(name: []const u8) bool {
    return name.len > 0 and name[0] == '@';
}

/// True when the contract `name` is a member of the `@`-rooted scope `path`
/// or of a scope nested in it: `@comptime.fs.open` is in `@comptime` and in
/// `@comptime.fs`. A module that declares such a contract may declare a block
/// of that scope, and no other module may.
pub fn inScope(name: []const u8, path: []const u8) bool {
    return name.len > path.len + 1 and std.mem.startsWith(u8, name, path) and name[path.len] == '.';
}

test "every contract is found by its own name" {
    for (entries) |e| {
        const got = find(e.name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(e.module, got.module);
        try std.testing.expect(isAtName(e.name));
    }
    try std.testing.expect(find("@NotAContract") == null);
}

test "a scoped contract is in its scope and in each enclosing scope" {
    try std.testing.expect(inScope("@comptime.fs.open", "@comptime"));
    try std.testing.expect(inScope("@comptime.fs.open", "@comptime.fs"));
    try std.testing.expect(!inScope("@comptime.fs.open", "@comptime.f"));
    try std.testing.expect(!inScope("@comptime.malloc", "@comptime.fs"));
    try std.testing.expect(!inScope("@comptime", "@comptime"));
}

test "the @SourceSite shape is the one lowering builds" {
    // `lowerCallerSite` emits these six fields, in this order. Changing either
    // side alone mis-lowers every `@caller`, so the table is the lock.
    const c = find("@SourceSite").?;
    const want = [_]Field{
        .{ .name = "file", .type_name = "string" },
        .{ .name = "declaration", .type_name = "string" },
        .{ .name = "line", .type_name = "i32" },
        .{ .name = "column", .type_name = "i32" },
        .{ .name = "ordinal", .type_name = "u64" },
        .{ .name = "id", .type_name = "u64" },
    };
    try std.testing.expectEqual(want.len, c.fields.len);
    for (want, c.fields) |a, b| {
        try std.testing.expectEqualStrings(a.name, b.name);
        try std.testing.expectEqualStrings(a.type_name, b.type_name);
    }
}

test "the @host shape is the one injection fills" {
    const c = find("@host").?;
    const want = [_]Field{
        .{ .name = "os", .type_name = "OperatingSystem" },
        .{ .name = "arch", .type_name = "Architecture" },
        .{ .name = "pointerSize", .type_name = "i64" },
        .{ .name = "isSimulator", .type_name = "bool" },
        .{ .name = "errorTraces", .type_name = "bool" },
        .{ .name = "isTest", .type_name = "bool" },
        .{ .name = "safety", .type_name = "bool" },
        .{ .name = "cpu", .type_name = "CpuFeatures" },
    };
    try std.testing.expectEqual(want.len, c.fields.len);
    for (want, c.fields) |a, b| {
        try std.testing.expectEqualStrings(a.name, b.name);
        try std.testing.expectEqualStrings(a.type_name, b.type_name);
    }
}

test "the @TestEntry shape is the one lowering builds" {
    const c = find("@TestEntry").?;
    const want = [_]Field{
        .{ .name = "name", .type_name = "string" },
        .{ .name = "scope", .type_name = "string" },
        .{ .name = "file", .type_name = "string" },
        .{ .name = "line", .type_name = "i32" },
        .{ .name = "stage", .type_name = "TestStage" },
        .{ .name = "checkLeaks", .type_name = "bool" },
        .{ .name = "serial", .type_name = "bool" },
        .{ .name = "skip", .type_name = "?string" },
        .{ .name = "fnPtr", .type_name = "?TestFn" },
    };
    try std.testing.expectEqual(want.len, c.fields.len);
    for (want, c.fields) |a, b| {
        try std.testing.expectEqualStrings(a.name, b.name);
        try std.testing.expectEqualStrings(a.type_name, b.type_name);
    }
}

test "the recognized field spellings are the ones the compiler matches on" {
    // `conversions.zig` gates the raw-view conversions on these names,
    // `lower/expr.zig` keys a closure literal's slots on them, and
    // `lower/build_block.zig` synthesizes `@BuildShape` by them, so a rename on
    // one side alone stops matching in silence.
    const want = [_]struct { name: []const u8, fields: []const []const u8 }{
        .{ .name = "@BuildShape", .fields = &.{ "staticExpressions", "dynamicRegions", "knownBytes", "maxAlignment" } },
        .{ .name = "@Closure", .fields = &.{ "fnPtr", "env" } },
        .{ .name = "@Interface", .fields = &.{ "ctx", "typeId" } },
        .{ .name = "@Any", .fields = &.{ "data", "typeId" } },
    };
    for (want) |w| {
        const c = find(w.name).?;
        try std.testing.expectEqual(w.fields.len, c.fields.len);
        for (w.fields, c.fields) |a, b| try std.testing.expectEqualStrings(a, b.name);
    }
}

test "a type constructor's arguments are classified per head" {
    try std.testing.expect(isTypeConstructor(int_head));
    try std.testing.expect(!takesTypeArg(int_head, 0));
    try std.testing.expect(!takesTypeArg(int_head, 1));
    try std.testing.expect(!takesTypeArg(vector_head, 0));
    try std.testing.expect(takesTypeArg(vector_head, 1));
    try std.testing.expect(!takesTypeArg(array_head, 0));
    try std.testing.expect(takesTypeArg(array_head, 1));
    try std.testing.expect(takesTypeArg(slice_head, 0));
    try std.testing.expect(takesTypeArg(slice_head, 1));
}

test "candidatePath joins a root to the owning module" {
    const p = try candidatePath(std.testing.allocator, "/opt/sx/library", "modules/std/core.sx");
    defer std.testing.allocator.free(p);
    try std.testing.expectEqualStrings("/opt/sx/library/modules/std/core.sx", p);
}

test "declaredIn proves nothing without a library root" {
    const c = find("@SourceSite").?;
    try std.testing.expect(!declaredIn(std.testing.allocator, c, "library/modules/std/core.sx", &.{}));
    try std.testing.expect(!declaredIn(std.testing.allocator, c, null, &.{}));
}

test "Owners gives the answers of declaredIn, also when it asks its memo" {
    const corpus_paths = @import("corpus_paths");
    const a = std.testing.allocator;
    const roots: []const []const u8 = &.{corpus_paths.library_dir};
    const c = find("@SourceSite").?;
    const owner = try std.fs.path.join(a, &.{ corpus_paths.library_dir, c.module });
    defer a.free(owner);
    const other = try std.fs.path.join(a, &.{ corpus_paths.library_dir, "modules/std.sx" });
    defer a.free(other);
    try std.testing.expect(declaredIn(a, c, owner, roots));
    try std.testing.expect(!declaredIn(a, c, other, roots));

    var owners = Owners.init(a, roots);
    defer owners.deinit();
    for (0..2) |_| {
        try std.testing.expect(owners.declares(c, owner));
        try std.testing.expect(!owners.declares(c, other));
        try std.testing.expect(!owners.declares(c, null));
    }
}

test "std/target/cpu.sx declares the fields of src/cpu_features.zig, in its order" {
    const cpu_features = @import("cpu_features.zig");
    const corpus_paths = @import("corpus_paths");
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ corpus_paths.library_dir, "modules/std/target/cpu.sx" });
    const src = try std.Io.Dir.readFileAlloc(.cwd(), io, path, a, .limited(1 << 20));

    const structs = [_]struct { arch: cpu_features.Arch, field: []const u8, type_name: []const u8 }{
        .{ .arch = .x86, .field = "x86", .type_name = "X86Features" },
        .{ .arch = .aarch64, .field = "aarch64", .type_name = "AArch64Features" },
        .{ .arch = .wasm, .field = "wasm", .type_name = "WasmFeatures" },
    };
    var top: std.ArrayList([]const u8) = .empty;
    try structFields(a, src, "CpuFeatures", &top);
    try std.testing.expectEqual(structs.len, top.items.len);
    for (structs, top.items) |want, got| {
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}: {s}", .{ want.field, want.type_name }), got);
    }
    for (structs) |want| {
        var fields: std.ArrayList([]const u8) = .empty;
        try structFields(a, src, want.type_name, &fields);
        var i: usize = 0;
        for (cpu_features.features) |f| {
            if (f.arch != want.arch) continue;
            try std.testing.expect(i < fields.items.len);
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}: bool", .{f.sx_name}), fields.items[i]);
            i += 1;
        }
        try std.testing.expectEqual(i, fields.items.len);
    }
}

test "compiler/cpu_features.sx declares the entries of src/cpu_features.zig, in its order" {
    const cpu_features = @import("cpu_features.zig");
    const corpus_paths = @import("corpus_paths");
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ corpus_paths.build_root, "compiler/cpu_features.sx" });
    const src = try std.Io.Dir.readFileAlloc(.cwd(), io, path, a, .limited(1 << 20));

    const arch_head = "\n    Arch :: enum u8 {\n";
    const arch_start = (std.mem.indexOf(u8, src, arch_head) orelse return error.ArchMissing) + arch_head.len;
    var arch_lines = std.mem.splitScalar(u8, src[arch_start..], '\n');
    const arch_values = std.enums.values(cpu_features.Arch);
    var ai: usize = 0;
    while (arch_lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " ");
        if (std.mem.eql(u8, trimmed, "}")) break;
        try std.testing.expect(ai < arch_values.len);
        const want = try std.fmt.allocPrint(a, "{s} = {d};", .{ @tagName(arch_values[ai]), @intFromEnum(arch_values[ai]) });
        try std.testing.expectEqualStrings(want, trimmed);
        ai += 1;
    } else return error.ArchUnterminated;
    try std.testing.expectEqual(arch_values.len, ai);

    const table_head = try std.fmt.allocPrint(a, "\n    FEATURES : [{d}]Feature : .[\n", .{cpu_features.features.len});
    const table_start = (std.mem.indexOf(u8, src, table_head) orelse return error.TableMissing) + table_head.len;
    var lines = std.mem.splitScalar(u8, src[table_start..], '\n');
    var i: usize = 0;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " ");
        if (std.mem.eql(u8, trimmed, "];")) break;
        try std.testing.expect(i < cpu_features.features.len);
        const f = cpu_features.features[i];
        const want = try std.fmt.allocPrint(
            a,
            ".{{ arch = .{s}, sxName = \"{s}\", llvmName = \"{s}\", userspace = {s} }},",
            .{ @tagName(f.arch), f.sx_name, f.llvm_name, if (f.userspace) "true" else "false" },
        );
        try std.testing.expectEqualStrings(want, trimmed);
        i += 1;
    } else return error.TableUnterminated;
    try std.testing.expectEqual(cpu_features.features.len, i);
}

test "compiler/cpu_features.sx CPU profiles match LLVM TargetConfig" {
    const cpu_features = @import("cpu_features.zig");
    const llvm_c = @import("llvm_api.zig").c;
    const target = @import("target.zig");
    const corpus_paths = @import("corpus_paths");
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ corpus_paths.build_root, "compiler/cpu_features.sx" });
    const src = try std.Io.Dir.readFileAlloc(.cwd(), io, path, a, .limited(1 << 20));

    const pool_prefix = "\n    CPU_PROFILE_FEATURES : [";
    const pool_start = (std.mem.indexOf(u8, src, pool_prefix) orelse return error.CpuProfilePoolMissing) + pool_prefix.len;
    const pool_len_end = std.mem.indexOfScalarPos(u8, src, pool_start, ']') orelse return error.CpuProfilePoolMalformed;
    const declared_pool_len = try std.fmt.parseInt(usize, src[pool_start..pool_len_end], 10);
    const pool_tag = "]u16 : .[";
    try std.testing.expect(std.mem.startsWith(u8, src[pool_len_end..], pool_tag));
    const pool_body_start = pool_len_end + pool_tag.len;
    const pool_body_end = std.mem.indexOfPos(u8, src, pool_body_start, "];") orelse return error.CpuProfilePoolUnterminated;

    var pool: std.ArrayList(u16) = .empty;
    var pool_it = std.mem.tokenizeAny(u8, src[pool_body_start..pool_body_end], ", \t\r\n");
    while (pool_it.next()) |tok| {
        try pool.append(a, try std.fmt.parseInt(u16, tok, 10));
    }
    try std.testing.expectEqual(declared_pool_len, pool.items.len);

    const ProfileRow = struct {
        arch: cpu_features.Arch,
        name: [:0]const u8,
        start: usize,
        len: usize,
    };
    const rows_prefix = "\n    CPU_PROFILES : [";
    const rows_start = (std.mem.indexOf(u8, src, rows_prefix) orelse return error.CpuProfilesTableMissing) + rows_prefix.len;
    const rows_len_end = std.mem.indexOfScalarPos(u8, src, rows_start, ']') orelse return error.CpuProfilesTableMalformed;
    const declared_rows_len = try std.fmt.parseInt(usize, src[rows_start..rows_len_end], 10);
    const rows_tag = "]CpuProfile : .[\n";
    try std.testing.expect(std.mem.startsWith(u8, src[rows_len_end..], rows_tag));

    var rows: std.ArrayList(ProfileRow) = .empty;
    var row_lines = std.mem.splitScalar(u8, src[rows_len_end + rows_tag.len ..], '\n');
    while (row_lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " ");
        if (std.mem.eql(u8, trimmed, "];")) break;
        const arch_pre = ".{ arch = .";
        try std.testing.expect(std.mem.startsWith(u8, trimmed, arch_pre));
        const after_arch = trimmed[arch_pre.len..];
        const name_sep = ", name = \"";
        const arch_end = std.mem.indexOf(u8, after_arch, name_sep) orelse return error.CpuProfileRowMalformed;
        const arch_str = after_arch[0..arch_end];
        const arch: cpu_features.Arch = if (std.mem.eql(u8, arch_str, "x86"))
            .x86
        else if (std.mem.eql(u8, arch_str, "aarch64"))
            .aarch64
        else if (std.mem.eql(u8, arch_str, "wasm"))
            .wasm
        else
            return error.CpuProfileRowMalformed;
        const after_name_open = after_arch[arch_end + name_sep.len ..];
        const start_sep = "\", start = ";
        const name_end = std.mem.indexOf(u8, after_name_open, start_sep) orelse return error.CpuProfileRowMalformed;
        const name_z = try a.dupeZ(u8, after_name_open[0..name_end]);
        const after_start = after_name_open[name_end + start_sep.len ..];
        const len_sep = ", len = ";
        const start_end = std.mem.indexOf(u8, after_start, len_sep) orelse return error.CpuProfileRowMalformed;
        const start_val = try std.fmt.parseInt(usize, after_start[0..start_end], 10);
        const after_len = after_start[start_end + len_sep.len ..];
        const suffix = " },";
        try std.testing.expect(std.mem.endsWith(u8, after_len, suffix));
        const len_val = try std.fmt.parseInt(usize, after_len[0 .. after_len.len - suffix.len], 10);
        try std.testing.expect(start_val + len_val <= pool.items.len);
        try rows.append(a, .{ .arch = arch, .name = name_z, .start = start_val, .len = len_val });
    } else return error.CpuProfilesTableUnterminated;
    try std.testing.expectEqual(declared_rows_len, rows.items.len);

    const ArchQuery = struct {
        names: [][*:0]const u8,
        indices: []u16,
        enabled: []?bool,
    };
    var arch_queries: [3]ArchQuery = undefined;
    for ([_]cpu_features.Arch{ .x86, .aarch64, .wasm }, 0..) |arch, qi| {
        var count: usize = 0;
        for (cpu_features.features) |f| {
            if (f.arch == arch) count += 1;
        }
        const names = try a.alloc([*:0]const u8, count);
        const indices = try a.alloc(u16, count);
        const enabled = try a.alloc(?bool, count);
        var ai: usize = 0;
        for (cpu_features.features, 0..) |f, idx| {
            if (f.arch != arch) continue;
            names[ai] = f.llvm_name.ptr;
            indices[ai] = @intCast(idx);
            ai += 1;
        }
        arch_queries[qi] = .{ .names = names, .indices = indices, .enabled = enabled };
    }

    for (rows.items) |row| {
        const triple: [:0]const u8 = switch (row.arch) {
            .x86 => "x86_64-unknown-linux-gnu",
            .aarch64 => "aarch64-unknown-linux-gnu",
            .wasm => "wasm32-unknown-unknown",
        };
        try std.testing.expect(llvm_c.sx_llvm_cpu_is_valid(triple.ptr, row.name.ptr) != 0);
        const q = arch_queries[@intFromEnum(row.arch)];
        const tc = target.TargetConfig{ .triple = triple.ptr, .cpu = row.name.ptr };
        tc.baselineHasFeatures(q.names, q.enabled);
        var want: std.ArrayList(u16) = .empty;
        for (q.enabled, 0..) |on, ei| {
            if (on orelse false) try want.append(a, q.indices[ei]);
        }
        try std.testing.expectEqualSlices(u16, want.items, pool.items[row.start .. row.start + row.len]);
    }

    const DefaultCheck = struct {
        arch: cpu_features.Arch,
        cpu_name: []const u8,
        const_name: []const u8,
        triples: []const [:0]const u8,
    };
    const defaults = [_]DefaultCheck{
        .{
            .arch = .x86,
            .cpu_name = "generic",
            .const_name = "CPU_X86_GENERIC",
            .triples = &.{
                "x86_64-unknown-linux-gnu",
                "x86_64-apple-darwin",
                "x86_64-pc-windows-msvc",
                "x86_64-unknown-none-elf",
                "x86_64-unknown-uefi",
            },
        },
        .{
            .arch = .aarch64,
            .cpu_name = "generic",
            .const_name = "CPU_AARCH64_GENERIC",
            .triples = &.{
                "aarch64-unknown-linux-gnu",
                "aarch64-apple-ios",
                "aarch64-apple-ios-simulator",
                "aarch64-linux-android21",
                "aarch64-unknown-none-elf",
            },
        },
        .{
            .arch = .aarch64,
            .cpu_name = "apple-m1",
            .const_name = "CPU_AARCH64_APPLE_M1",
            .triples = &.{"arm64-apple-darwin"},
        },
        .{
            .arch = .wasm,
            .cpu_name = "generic",
            .const_name = "CPU_WASM_GENERIC",
            .triples = &.{
                "wasm32-unknown-unknown",
                "wasm32-unknown-emscripten",
                "wasm64-unknown-unknown",
            },
        },
    };

    for (defaults) |def| {
        const matched_idx: usize = for (rows.items, 0..) |row, idx| {
            if (row.arch == def.arch and std.mem.eql(u8, row.name, def.cpu_name)) break idx;
        } else return error.DefaultCpuProfileMissing;
        const matched = rows.items[matched_idx];
        const const_decl = try std.fmt.allocPrint(a, "\n    {s} : u32 : {d};\n", .{ def.const_name, matched_idx });
        try std.testing.expect(std.mem.indexOf(u8, src, const_decl) != null);
        const q = arch_queries[@intFromEnum(def.arch)];
        for (def.triples) |triple| {
            const tc = target.TargetConfig{ .triple = triple.ptr };
            tc.baselineHasFeatures(q.names, q.enabled);
            var want: std.ArrayList(u16) = .empty;
            for (q.enabled, 0..) |on, ei| {
                if (on orelse false) try want.append(a, q.indices[ei]);
            }
            try std.testing.expectEqualSlices(u16, want.items, pool.items[matched.start .. matched.start + matched.len]);
        }
    }
}

/// The `name: type` lines of the top-level `name :: struct { … }` in `src`.
fn structFields(a: std.mem.Allocator, src: []const u8, name: []const u8, out: *std.ArrayList([]const u8)) !void {
    const head = try std.fmt.allocPrint(a, "\n{s} :: struct {{\n", .{name});
    const start = (std.mem.indexOf(u8, src, head) orelse return error.StructMissing) + head.len;
    var lines = std.mem.splitScalar(u8, src[start..], '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, "}")) return;
        const trimmed = std.mem.trim(u8, line, " ");
        try out.append(a, std.mem.trimEnd(u8, trimmed, ";"));
    }
    return error.StructUnterminated;
}

const SxImplication = struct {
    feature: u16,
    implied: u16,
};

fn parseSxImplications(a: std.mem.Allocator, src: []const u8) ![]const SxImplication {
    const prefix = "\n    IMPLICATIONS : [";
    const start = (std.mem.indexOf(u8, src, prefix) orelse return error.ImplicationsTableMissing) + prefix.len;
    const len_end = std.mem.indexOfScalarPos(u8, src, start, ']') orelse return error.ImplicationsTableMalformed;
    const declared_len = try std.fmt.parseInt(usize, src[start..len_end], 10);
    const body_tag = "]Implication : .[\n";
    if (!std.mem.startsWith(u8, src[len_end..], body_tag)) return error.ImplicationsTableMalformed;

    var out: std.ArrayList(SxImplication) = .empty;
    var lines = std.mem.splitScalar(u8, src[len_end + body_tag.len ..], '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " ");
        if (std.mem.eql(u8, trimmed, "];")) break;
        const feat_prefix = ".{ feature = ";
        if (!std.mem.startsWith(u8, trimmed, feat_prefix)) return error.ImplicationRowMalformed;
        const after_feat = trimmed[feat_prefix.len..];
        const sep = ", implied = ";
        const sep_pos = std.mem.indexOf(u8, after_feat, sep) orelse return error.ImplicationRowMalformed;
        const feature = try std.fmt.parseInt(u16, after_feat[0..sep_pos], 10);
        const after_imp = after_feat[sep_pos + sep.len ..];
        const suffix = " },";
        if (!std.mem.endsWith(u8, after_imp, suffix)) return error.ImplicationRowMalformed;
        const implied = try std.fmt.parseInt(u16, after_imp[0 .. after_imp.len - suffix.len], 10);
        try out.append(a, .{ .feature = feature, .implied = implied });
    } else return error.ImplicationsTableUnterminated;
    try std.testing.expectEqual(declared_len, out.items.len);
    return out.toOwnedSlice(a);
}

const SxCpuid = struct {
    leaf: u32,
    subleaf: u32 = 0,
    reg: u8,
    bit: u8,
    os: u32 = 0,
};

const SxAuxval = struct {
    at: u8,
    mask: u64,
};

const SxSysctlKey = struct {
    name: []const u8,
    fallback: ?[]const u8 = null,
};

const SxProbe = union(enum) {
    cpuid: SxCpuid,
    auxval: SxAuxval,
    sysctl: []const SxSysctlKey,
    windows: u32,
};

const SxProbeEntry = struct {
    llvm_name: []const u8,
    probe: SxProbe,
};

const SxProbeParser = struct {
    const sxlex = @import("sxlex");
    const Tag = sxlex.token.Tag;
    const Index = sxlex.token_list.Index;

    a: std.mem.Allocator,
    tl: sxlex.token_list.TokenList,
    pos: usize = 0,
    consts: std.StringHashMapUnmanaged(u64) = .empty,
    imported_consts: ?*const std.StringHashMapUnmanaged(u64) = null,
    apx_probe: ?SxCpuid = null,
    arm_prefix: ?[]const u8 = null,

    const TableKind = enum {
        x86_entries,
        auxval_entries,
        llvm_entries,
    };

    fn initTables(a: std.mem.Allocator, src: []const u8) !SxProbeParser {
        const src_z = try a.dupeZ(u8, src);
        var self = SxProbeParser{
            .a = a,
            .tl = try sxlex.lexer.lex(a, src_z),
        };
        try self.loadConsts();
        try self.loadApxEntry();
        return self;
    }

    fn initLlvm(a: std.mem.Allocator, src: []const u8, shared_consts: *const std.StringHashMapUnmanaged(u64)) !SxProbeParser {
        const src_z = try a.dupeZ(u8, src);
        var self = SxProbeParser{
            .a = a,
            .tl = try sxlex.lexer.lex(a, src_z),
            .imported_consts = shared_consts,
        };
        try self.loadConsts();
        try self.loadArmKey();
        return self;
    }

    fn tagAt(self: *const SxProbeParser, i: usize) Tag {
        if (i >= self.tl.tags.len) return .eof;
        return self.tl.tags[i];
    }

    fn textAt(self: *const SxProbeParser, i: usize) []const u8 {
        if (i >= self.tl.tags.len) return "";
        return self.tl.slice(@enumFromInt(@as(u32, @intCast(i))));
    }

    fn curTag(self: *const SxProbeParser) Tag {
        return self.tagAt(self.pos);
    }

    fn curText(self: *const SxProbeParser) []const u8 {
        return self.textAt(self.pos);
    }

    fn expectTag(self: *SxProbeParser, want: Tag) !void {
        if (self.curTag() != want) return error.UnexpectedToken;
        self.pos += 1;
    }

    fn expectIdent(self: *SxProbeParser, want: []const u8) !void {
        if (self.curTag() != .identifier or !std.mem.eql(u8, self.curText(), want)) return error.UnexpectedToken;
        self.pos += 1;
    }

    fn parseString(self: *SxProbeParser) ![]const u8 {
        if (self.curTag() != .string_literal) return error.ExpectedString;
        const raw = self.curText();
        self.pos += 1;
        if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return error.ExpectedString;
        const inner = raw[1 .. raw.len - 1];
        if (std.mem.indexOfScalar(u8, inner, '\\') != null) return error.UnsupportedStringEscape;
        return inner;
    }

    fn parseOptString(self: *SxProbeParser) !?[]const u8 {
        if (self.curTag() == .kw_null) {
            self.pos += 1;
            return null;
        }
        return try self.parseString();
    }

    const IntExprError = error{ UnexpectedToken, ExpectedIntExpr, UnknownConstant } || std.fmt.ParseIntError;

    fn parseIntPrimary(self: *SxProbeParser) IntExprError!u64 {
        if (self.curTag() == .l_paren) {
            self.pos += 1;
            const v = try self.parseIntExpr();
            try self.expectTag(.r_paren);
            return v;
        }
        if (self.curTag() == .int_literal) {
            const raw = self.curText();
            self.pos += 1;
            return try std.fmt.parseInt(u64, raw, 0);
        }
        if (self.curTag() == .identifier) {
            const name = self.curText();
            self.pos += 1;
            if (self.curTag() == .dot and self.tagAt(self.pos + 1) == .identifier) {
                self.pos += 1;
                const field = self.curText();
                self.pos += 1;
                if (std.mem.eql(u8, name, "cpu_probe_tables")) {
                    if (self.imported_consts) |imported| {
                        return imported.get(field) orelse error.UnknownConstant;
                    }
                }
                return error.UnknownConstant;
            }
            return self.consts.get(name) orelse error.UnknownConstant;
        }
        return error.ExpectedIntExpr;
    }

    fn parseIntShift(self: *SxProbeParser) IntExprError!u64 {
        var v = try self.parseIntPrimary();
        while (self.curTag() == .less_less) {
            self.pos += 1;
            const sh = try self.parseIntPrimary();
            v <<= @intCast(sh);
        }
        return v;
    }

    fn parseIntExpr(self: *SxProbeParser) IntExprError!u64 {
        var v = try self.parseIntShift();
        while (self.curTag() == .pipe) {
            self.pos += 1;
            v |= try self.parseIntShift();
        }
        return v;
    }

    fn parseCpuidStruct(self: *SxProbeParser) !SxCpuid {
        try self.expectTag(.dot);
        try self.expectTag(.l_brace);
        var leaf: ?u32 = null;
        var subleaf: u32 = 0;
        var reg: ?u8 = null;
        var bit: ?u8 = null;
        var os: u32 = 0;
        while (self.curTag() != .r_brace) {
            if (self.curTag() != .identifier) return error.UnexpectedToken;
            const field = self.curText();
            self.pos += 1;
            try self.expectTag(.equal);
            const val = try self.parseIntExpr();
            if (std.mem.eql(u8, field, "leaf")) {
                leaf = @intCast(val);
            } else if (std.mem.eql(u8, field, "subleaf")) {
                subleaf = @intCast(val);
            } else if (std.mem.eql(u8, field, "reg")) {
                reg = @intCast(val);
            } else if (std.mem.eql(u8, field, "bit")) {
                bit = @intCast(val);
            } else if (std.mem.eql(u8, field, "os")) {
                os = @intCast(val);
            } else {
                return error.UnknownCpuidField;
            }
            if (self.curTag() == .comma) self.pos += 1;
        }
        try self.expectTag(.r_brace);
        return .{
            .leaf = leaf orelse return error.MissingCpuidField,
            .subleaf = subleaf,
            .reg = reg orelse return error.MissingCpuidField,
            .bit = bit orelse return error.MissingCpuidField,
            .os = os,
        };
    }

    fn parseAuxvalMask(self: *SxProbeParser) !u64 {
        if (self.curTag() == .identifier and self.tagAt(self.pos + 1) == .l_paren) {
            const helper = self.curText();
            const want_args: usize = if (std.mem.eql(u8, helper, "bit1"))
                1
            else if (std.mem.eql(u8, helper, "bit2"))
                2
            else if (std.mem.eql(u8, helper, "bit4"))
                4
            else
                return error.UnknownAuxvalHelper;
            self.pos += 2;
            var mask: u64 = 0;
            var count: usize = 0;
            while (self.curTag() != .r_paren) {
                const bit = try self.parseIntExpr();
                mask |= @as(u64, 1) << @intCast(bit);
                count += 1;
                if (self.curTag() == .comma) self.pos += 1;
            }
            try self.expectTag(.r_paren);
            if (count != want_args) return error.WrongHelperArity;
            return mask;
        }
        return try self.parseIntExpr();
    }

    fn parseAuxvalStruct(self: *SxProbeParser) !SxAuxval {
        try self.expectTag(.dot);
        try self.expectTag(.l_brace);
        var at: ?u8 = null;
        var mask: ?u64 = null;
        while (self.curTag() != .r_brace) {
            if (self.curTag() != .identifier) return error.UnexpectedToken;
            const field = self.curText();
            self.pos += 1;
            try self.expectTag(.equal);
            if (std.mem.eql(u8, field, "at")) {
                at = @intCast(try self.parseIntExpr());
            } else if (std.mem.eql(u8, field, "mask")) {
                mask = try self.parseAuxvalMask();
            } else {
                return error.UnknownAuxvalField;
            }
            if (self.curTag() == .comma) self.pos += 1;
        }
        try self.expectTag(.r_brace);
        return .{
            .at = at orelse return error.MissingAuxvalField,
            .mask = mask orelse return error.MissingAuxvalField,
        };
    }

    fn parseSysctlKey(self: *SxProbeParser) !SxSysctlKey {
        if (self.curTag() == .identifier and std.mem.eql(u8, self.curText(), "armKey")) {
            self.pos += 1;
            try self.expectTag(.l_paren);
            const feat = try self.parseString();
            try self.expectTag(.comma);
            const fb = try self.parseOptString();
            if (self.curTag() == .comma) self.pos += 1;
            try self.expectTag(.r_paren);
            const prefix = self.arm_prefix orelse return error.ArmKeyHelperMissing;
            return .{
                .name = try std.fmt.allocPrint(self.a, "{s}{s}", .{ prefix, feat }),
                .fallback = fb,
            };
        }
        try self.expectTag(.dot);
        try self.expectTag(.l_brace);
        var name: ?[]const u8 = null;
        var fb: ?[]const u8 = null;
        while (self.curTag() != .r_brace) {
            if (self.curTag() != .identifier) return error.UnexpectedToken;
            const field = self.curText();
            self.pos += 1;
            try self.expectTag(.equal);
            if (std.mem.eql(u8, field, "name")) {
                name = try self.parseString();
            } else if (std.mem.eql(u8, field, "fallback")) {
                fb = try self.parseOptString();
            } else {
                return error.UnknownSysctlKeyField;
            }
            if (self.curTag() == .comma) self.pos += 1;
        }
        try self.expectTag(.r_brace);
        return .{
            .name = name orelse return error.MissingSysctlKeyField,
            .fallback = fb,
        };
    }

    fn parseSysctlList(self: *SxProbeParser) ![]const SxSysctlKey {
        if (self.curTag() != .identifier) return error.UnknownSysctlHelper;
        const helper = self.curText();
        const want_args: usize = if (std.mem.eql(u8, helper, "sysctl1"))
            1
        else if (std.mem.eql(u8, helper, "sysctl2"))
            2
        else if (std.mem.eql(u8, helper, "sysctl4"))
            4
        else
            return error.UnknownSysctlHelper;
        self.pos += 1;
        try self.expectTag(.l_paren);
        var keys: std.ArrayList(SxSysctlKey) = .empty;
        while (self.curTag() != .r_paren) {
            try keys.append(self.a, try self.parseSysctlKey());
            if (self.curTag() == .comma) self.pos += 1;
        }
        try self.expectTag(.r_paren);
        if (keys.items.len != want_args) return error.WrongHelperArity;
        return keys.toOwnedSlice(self.a);
    }

    fn parseProbeExpr(self: *SxProbeParser) !SxProbe {
        try self.expectTag(.dot);
        if (self.curTag() != .identifier) return error.UnexpectedToken;
        const kind = self.curText();
        self.pos += 1;
        try self.expectTag(.l_paren);
        const probe: SxProbe = if (std.mem.eql(u8, kind, "cpuid"))
            .{ .cpuid = try self.parseCpuidStruct() }
        else if (std.mem.eql(u8, kind, "auxval"))
            .{ .auxval = try self.parseAuxvalStruct() }
        else if (std.mem.eql(u8, kind, "sysctl"))
            .{ .sysctl = try self.parseSysctlList() }
        else if (std.mem.eql(u8, kind, "windows"))
            .{ .windows = @intCast(try self.parseIntExpr()) }
        else
            return error.UnknownProbeKind;
        try self.expectTag(.r_paren);
        return probe;
    }

    fn findFnBody(self: *SxProbeParser, fn_name: []const u8) !usize {
        var i: usize = 0;
        while (i + 2 < self.tl.tags.len) : (i += 1) {
            if (self.tagAt(i) == .identifier and
                std.mem.eql(u8, self.textAt(i), fn_name) and
                self.tagAt(i + 1) == .colon_colon)
            {
                var j = i + 2;
                while (j < self.tl.tags.len and self.tagAt(j) != .l_brace) : (j += 1) {}
                if (j >= self.tl.tags.len) return error.FnBodyMissing;
                return j + 1;
            }
        }
        return error.FnMissing;
    }

    fn loadConsts(self: *SxProbeParser) !void {
        var i: usize = 0;
        while (i + 5 < self.tl.tags.len) : (i += 1) {
            if (self.tl.depths[i] == 1 and
                self.tagAt(i) == .identifier and
                self.tagAt(i + 1) == .colon and
                self.tagAt(i + 2) == .identifier and
                self.tagAt(i + 3) == .colon)
            {
                const ty = self.textAt(i + 2);
                if (std.mem.eql(u8, ty, "u8") or std.mem.eql(u8, ty, "u32") or std.mem.eql(u8, ty, "u64")) {
                    self.pos = i + 4;
                    const val = try self.parseIntExpr();
                    try self.expectTag(.semicolon);
                    try self.consts.put(self.a, self.textAt(i), val);
                }
            }
        }
    }

    fn loadArmKey(self: *SxProbeParser) !void {
        self.pos = try self.findFnBody("armKey");
        while (self.curTag() != .r_brace and self.curTag() != .eof) {
            if (self.curTag() == .identifier and std.mem.eql(u8, self.curText(), "concat")) {
                self.pos += 1;
                try self.expectTag(.l_paren);
                self.arm_prefix = try self.parseString();
                break;
            }
            self.pos += 1;
        }
        if (self.arm_prefix == null) return error.ArmKeyHelperMissing;
    }

    fn loadApxEntry(self: *SxProbeParser) !void {
        self.pos = try self.findFnBody("apxEntry");
        while (self.curTag() != .r_brace and self.curTag() != .eof) {
            if (self.curTag() == .identifier and std.mem.eql(u8, self.curText(), "probe") and
                self.tagAt(self.pos + 1) == .equal)
            {
                self.pos += 2;
                self.apx_probe = try self.parseCpuidStruct();
                return;
            }
            self.pos += 1;
        }
        return error.ApxEntryHelperMissing;
    }

    fn expectDelegatedTable(self: *SxProbeParser, fn_name: []const u8, source_fn: []const u8, probe_tag: []const u8) !void {
        self.pos = try self.findFnBody(fn_name);
        var depth: usize = 1;
        var saw_source = false;
        var saw_probe = false;
        while (depth > 0 and self.curTag() != .eof) {
            if (self.curTag() == .l_brace) {
                depth += 1;
            } else if (self.curTag() == .r_brace) {
                depth -= 1;
            } else if (self.curTag() == .identifier and std.mem.eql(u8, self.curText(), "cpu_probe_tables") and
                self.tagAt(self.pos + 1) == .dot and
                self.tagAt(self.pos + 2) == .identifier and std.mem.eql(u8, self.textAt(self.pos + 2), source_fn) and
                self.tagAt(self.pos + 3) == .l_paren and self.tagAt(self.pos + 4) == .r_paren)
            {
                saw_source = true;
            } else if (self.curTag() == .dot and
                self.tagAt(self.pos + 1) == .identifier and std.mem.eql(u8, self.textAt(self.pos + 1), probe_tag) and
                self.tagAt(self.pos + 2) == .l_paren)
            {
                saw_probe = true;
            }
            self.pos += 1;
        }
        if (!saw_source or !saw_probe) return error.DelegatedTableMissing;
    }

    fn parseTable(self: *SxProbeParser, fn_name: []const u8, kind: TableKind) ![]const SxProbeEntry {
        const elem_type: []const u8 = switch (kind) {
            .x86_entries => "X86Entry",
            .auxval_entries => "AuxvalEntry",
            .llvm_entries => "Entry",
        };
        self.pos = try self.findFnBody(fn_name);
        try self.expectIdent("t");
        try self.expectTag(.colon);
        try self.expectIdent("List");
        try self.expectTag(.l_paren);
        try self.expectIdent(elem_type);
        try self.expectTag(.r_paren);
        try self.expectTag(.equal);
        try self.expectTag(.dot);
        try self.expectTag(.l_brace);
        try self.expectTag(.r_brace);
        try self.expectTag(.semicolon);

        var out: std.ArrayList(SxProbeEntry) = .empty;
        while (self.curTag() != .kw_return) {
            try self.expectIdent("t");
            try self.expectTag(.dot);
            try self.expectIdent("append");
            try self.expectTag(.l_paren);
            if (kind == .x86_entries and self.curTag() == .identifier and std.mem.eql(u8, self.curText(), "apxEntry")) {
                self.pos += 1;
                try self.expectTag(.l_paren);
                const name = try self.parseString();
                try self.expectTag(.r_paren);
                try out.append(self.a, .{
                    .llvm_name = name,
                    .probe = .{ .cpuid = self.apx_probe orelse return error.ApxEntryHelperMissing },
                });
            } else {
                try self.expectTag(.dot);
                try self.expectTag(.l_brace);
                var llvm_name: ?[]const u8 = null;
                var probe: ?SxProbe = null;
                while (self.curTag() != .r_brace) {
                    if (self.curTag() != .identifier) return error.UnexpectedToken;
                    const field = self.curText();
                    self.pos += 1;
                    try self.expectTag(.equal);
                    if (std.mem.eql(u8, field, "llvmName")) {
                        llvm_name = try self.parseString();
                    } else if (std.mem.eql(u8, field, "probe")) {
                        probe = switch (kind) {
                            .x86_entries => .{ .cpuid = try self.parseCpuidStruct() },
                            .auxval_entries => .{ .auxval = try self.parseAuxvalStruct() },
                            .llvm_entries => try self.parseProbeExpr(),
                        };
                    } else {
                        return error.UnknownEntryField;
                    }
                    if (self.curTag() == .comma) self.pos += 1;
                }
                try self.expectTag(.r_brace);
                try out.append(self.a, .{
                    .llvm_name = llvm_name orelse return error.MissingEntryField,
                    .probe = probe orelse return error.MissingEntryField,
                });
            }
            try self.expectTag(.r_paren);
            try self.expectTag(.semicolon);
        }
        try self.expectTag(.kw_return);
        try self.expectIdent("t");
        try self.expectTag(.semicolon);
        try self.expectTag(.r_brace);
        return out.toOwnedSlice(self.a);
    }
};

fn expectProbeTableEqual(zig_table: []const @import("backend/llvm/cpu_probe.zig").Entry, sx_table: []const SxProbeEntry) !void {
    try std.testing.expectEqual(zig_table.len, sx_table.len);
    for (zig_table, sx_table) |z, s| {
        try std.testing.expectEqualStrings(z.llvm_name, s.llvm_name);
        switch (z.probe) {
            .cpuid => |zp| {
                try std.testing.expectEqual(std.meta.Tag(SxProbe).cpuid, std.meta.activeTag(s.probe));
                const sp = s.probe.cpuid;
                try std.testing.expectEqual(zp.leaf, sp.leaf);
                try std.testing.expectEqual(zp.subleaf, sp.subleaf);
                try std.testing.expectEqual(@as(u8, zp.reg), sp.reg);
                try std.testing.expectEqual(@as(u8, zp.bit), sp.bit);
                try std.testing.expectEqual(zp.os, sp.os);
            },
            .auxval => |za| {
                try std.testing.expectEqual(std.meta.Tag(SxProbe).auxval, std.meta.activeTag(s.probe));
                const sa = s.probe.auxval;
                var want_mask: u64 = 0;
                for (za.bits) |b| want_mask |= @as(u64, 1) << b;
                try std.testing.expectEqual(za.at, sa.at);
                try std.testing.expectEqual(want_mask, sa.mask);
            },
            .sysctl => |zk| {
                try std.testing.expectEqual(std.meta.Tag(SxProbe).sysctl, std.meta.activeTag(s.probe));
                const sk = s.probe.sysctl;
                try std.testing.expectEqual(zk.len, sk.len);
                for (zk, sk) |zkey, skey| {
                    try std.testing.expectEqualStrings(zkey.name, skey.name);
                    if (zkey.fallback) |zfb| {
                        try std.testing.expectEqualStrings(zfb, skey.fallback orelse return error.MissingSysctlFallback);
                    } else {
                        try std.testing.expect(skey.fallback == null);
                    }
                }
            },
            .windows => |zw| {
                try std.testing.expectEqual(std.meta.Tag(SxProbe).windows, std.meta.activeTag(s.probe));
                try std.testing.expectEqual(zw, s.probe.windows);
            },
        }
    }
}

test "compiler/cpu_features.sx implication table matches LLVM feature implications" {
    const cpu_features = @import("cpu_features.zig");
    const target = @import("target.zig");
    const corpus_paths = @import("corpus_paths");
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ corpus_paths.build_root, "compiler/cpu_features.sx" });
    const src = try std.Io.Dir.readFileAlloc(.cwd(), io, path, a, .limited(1 << 20));
    const got = try parseSxImplications(a, src);

    const ArchCase = struct {
        arch: cpu_features.Arch,
        triple: [:0]const u8,
    };
    const cases = [_]ArchCase{
        .{ .arch = .x86, .triple = "x86_64-unknown-linux-gnu" },
        .{ .arch = .aarch64, .triple = "aarch64-unknown-linux-gnu" },
        .{ .arch = .wasm, .triple = "wasm32-unknown-unknown" },
    };

    var want: std.ArrayList(SxImplication) = .empty;
    for (cases) |ac| {
        var count: usize = 0;
        for (cpu_features.features) |f| {
            if (f.arch == ac.arch) count += 1;
        }
        const names = try a.alloc([*:0]const u8, count);
        const indices = try a.alloc(u16, count);
        const base = try a.alloc(?bool, count);
        const with = try a.alloc(?bool, count);
        var ai: usize = 0;
        for (cpu_features.features, 0..) |f, idx| {
            if (f.arch != ac.arch) continue;
            names[ai] = f.llvm_name.ptr;
            indices[ai] = @intCast(idx);
            ai += 1;
        }
        const generic = target.TargetConfig{ .triple = ac.triple.ptr, .cpu = "generic", .features = "" };
        generic.baselineHasFeatures(names, base);
        var clear: std.ArrayList(u8) = .empty;
        for (names, base) |name, on| {
            if (on orelse false) {
                if (clear.items.len > 0) try clear.append(a, ',');
                try clear.append(a, '-');
                try clear.appendSlice(a, std.mem.span(name));
            }
        }
        var cleared = generic;
        cleared.features = (try a.dupeZ(u8, clear.items)).ptr;
        cleared.baselineHasFeatures(names, base);
        for (base) |on| try std.testing.expect(!(on orelse false));
        const sep = if (clear.items.len > 0) "," else "";
        for (names, indices, 0..) |name, src_idx, i| {
            var with_one = generic;
            with_one.features = (try std.fmt.allocPrintSentinel(a, "{s}{s}+{s}", .{ clear.items, sep, std.mem.span(name) }, 0)).ptr;
            with_one.baselineHasFeatures(names, with);
            for (with, indices, 0..) |on, dst_idx, k| {
                if (k == i) continue;
                if (on orelse false) {
                    try want.append(a, .{ .feature = src_idx, .implied = dst_idx });
                }
            }
        }
    }
    try std.testing.expectEqualSlices(SxImplication, want.items, got);
}

test "compiler/cpu_probe_tables.sx and compiler/backend/llvm/cpu_probe.sx probe tables and implication masks match src/backend/llvm/cpu_probe.zig" {
    const cpu_features = @import("cpu_features.zig");
    const cpu_probe = @import("backend/llvm/cpu_probe.zig");
    const corpus_paths = @import("corpus_paths");
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tables_path = try std.fs.path.join(a, &.{ corpus_paths.build_root, "compiler/cpu_probe_tables.sx" });
    const tables_src = try std.Io.Dir.readFileAlloc(.cwd(), io, tables_path, a, .limited(1 << 20));
    var tables_parser = try SxProbeParser.initTables(a, tables_src);

    const probe_path = try std.fs.path.join(a, &.{ corpus_paths.build_root, "compiler/backend/llvm/cpu_probe.sx" });
    const probe_src = try std.Io.Dir.readFileAlloc(.cwd(), io, probe_path, a, .limited(1 << 20));
    var llvm_parser = try SxProbeParser.initLlvm(a, probe_src, &tables_parser.consts);

    try llvm_parser.expectDelegatedTable("buildX86Table", "buildX86Entries", "cpuid");
    try llvm_parser.expectDelegatedTable("buildAarch64LinuxTable", "buildAarch64LinuxEntries", "auxval");

    const sx_x86 = try tables_parser.parseTable("buildX86Entries", .x86_entries);
    const sx_a64_linux = try tables_parser.parseTable("buildAarch64LinuxEntries", .auxval_entries);
    const sx_a64_darwin = try llvm_parser.parseTable("buildAarch64DarwinTable", .llvm_entries);
    const sx_a64_windows = try llvm_parser.parseTable("buildAarch64WindowsTable", .llvm_entries);

    try expectProbeTableEqual(&cpu_probe.x86_table, sx_x86);
    try expectProbeTableEqual(&cpu_probe.aarch64_linux_table, sx_a64_linux);
    try expectProbeTableEqual(&cpu_probe.aarch64_darwin_table, sx_a64_darwin);
    try expectProbeTableEqual(&cpu_probe.aarch64_windows_table, sx_a64_windows);

    const cf_path = try std.fs.path.join(a, &.{ corpus_paths.build_root, "compiler/cpu_features.sx" });
    const cf_src = try std.Io.Dir.readFileAlloc(.cwd(), io, cf_path, a, .limited(1 << 20));
    const sx_imps = try parseSxImplications(a, cf_src);

    const TripleCase = struct {
        triple: [:0]const u8,
        arch: cpu_features.Arch,
        zig_table: []const cpu_probe.Entry,
        sx_table: []const SxProbeEntry,
    };
    const cases = [_]TripleCase{
        .{ .triple = "x86_64-unknown-linux-gnu", .arch = .x86, .zig_table = &cpu_probe.x86_table, .sx_table = sx_x86 },
        .{ .triple = "x86_64-apple-darwin", .arch = .x86, .zig_table = &cpu_probe.x86_table, .sx_table = sx_x86 },
        .{ .triple = "x86_64-pc-windows-msvc", .arch = .x86, .zig_table = &cpu_probe.x86_table, .sx_table = sx_x86 },
        .{ .triple = "aarch64-unknown-linux-gnu", .arch = .aarch64, .zig_table = &cpu_probe.aarch64_linux_table, .sx_table = sx_a64_linux },
        .{ .triple = "aarch64-apple-darwin", .arch = .aarch64, .zig_table = &cpu_probe.aarch64_darwin_table, .sx_table = sx_a64_darwin },
        .{ .triple = "aarch64-unknown-windows-msvc", .arch = .aarch64, .zig_table = &cpu_probe.aarch64_windows_table, .sx_table = sx_a64_windows },
    };

    for (cases) |tc| {
        var want_buf: [63]u64 = undefined;
        const want = want_buf[0..tc.zig_table.len];
        cpu_probe.implications(.{ .triple = tc.triple.ptr }, tc.zig_table, want);

        var slot_of: [cpu_features.features.len]?usize = @splat(null);
        for (tc.sx_table, 0..) |entry, slot| {
            var found: ?usize = null;
            for (cpu_features.features, 0..) |f, idx| {
                if (f.arch == tc.arch and std.mem.eql(u8, f.llvm_name, entry.llvm_name)) {
                    found = idx;
                    break;
                }
            }
            const cat_idx = found orelse return error.UnknownProbeFeature;
            try std.testing.expect(slot_of[cat_idx] == null);
            slot_of[cat_idx] = slot;
        }
        var got_buf: [63]u64 = @splat(0);
        const got = got_buf[0..tc.sx_table.len];
        for (sx_imps) |imp| {
            if (slot_of[imp.feature]) |src_slot| {
                if (slot_of[imp.implied]) |dst_slot| {
                    if (src_slot != dst_slot) got[src_slot] |= @as(u64, 1) << @intCast(dst_slot);
                }
            }
        }
        try std.testing.expectEqualSlices(u64, want, got);
    }
}
