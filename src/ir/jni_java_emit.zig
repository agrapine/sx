// Java source emission for sx-defined `@JniClass("...") { ... }` decls.
//
// Given a `RuntimeClassDecl` that is not `@extern`, emit a `.java` source
// file that:
//
//   - declares a `public class` at the runtime_path's package + simple
//     name (e.g. `co/swipelab/Test/SxTestActivity` →
//     `package co.swipelab.Test; public class SxTestActivity`);
//   - extends the parent specified by `extends = Alias`; without one a
//     `main = true` class extends `android.app.Activity` and any other
//     class extends `java.lang.Object`;
//   - for each body-less `new` member, emits a constructor that passes its
//     arguments to `super`;
//   - for each method with a body, emits an `@Override` Java method
//     that calls a private native delegate `sx_<method>`; a method with
//     `@JniMethod(annotation = "pkg.Name")` carries `@pkg.Name` in place of
//     `@Override` and declares a method of its own;
//   - emits the matching `private native ... sx_<method>(...)` decls.
//
// The downstream pipeline feeds this through `javac` + `d8`, bundles the
// resulting `.dex` into the APK, and points the synthesized manifest's
// `<activity android:name="...">` at the `main = true` class. Each
// `private native sx_<method>` binds by name to the .so's mangled
// `Java_<pkg>_<Class>_sx_1<method>` export (`jni_descriptor.zig`).
//
// Type matrix covered:
//   - void return + primitive returns (i8/i16/i32/i64, u8/u16, bool,
//     f32/f64)
//   - `(self: *Self)` plus primitive params
//   - cross-class refs (`*Foo` where Foo is another declared
//     `@JniClass(…)`) lower to Foo's runtime path → Java
//     fully-qualified type
//   - `*void` → `Object` (opaque jobject)
//   - a method with `@JniMethod(descriptor = "(…)R")` takes its Java
//     parameter and return types from the descriptor, arrays included

const std = @import("std");
const ast = @import("../ast.zig");
const Allocator = std.mem.Allocator;

pub const EmitError = error{
    OutOfMemory,
    UnsupportedType,
    /// A method's `@JniMethod(descriptor = ...)` is not a method descriptor,
    /// or a type it names is not the Java type that the sx type of its
    /// parameter or of its result passes as.
    BadDescriptor,
};

pub const Options = struct {
    /// Map from sx alias → runtime path of declared `@JniClass` decls.
    /// Used to resolve `*Foo` cross-class refs in method signatures.
    classes: ?*const std.StringHashMap([]const u8) = null,
    /// Superclass of a `main = true` class that doesn't write
    /// `extends = ...;`. `android.app.Activity` is the standard base for
    /// Java-driven Activities — `NativeActivity` is the legacy NDK path that
    /// requires native_app_glue's `ANativeActivity_onCreate`.
    main_extends: []const u8 = "android.app.Activity",
    /// `System.loadLibrary(...)` argument for the emitted static init
    /// block. When set, the emitter inserts `static { System.loadLibrary
    /// (lib_name); }` so JNI native delegates can resolve at runtime.
    /// When null, no static init is emitted (caller must arrange .so
    /// loading some other way — e.g. another class's static init).
    lib_name: ?[]const u8 = null,
};

/// Inject a `static { System.loadLibrary("<lib>"); }` block into an already-
/// rendered Java source. Used when the output path isn't known until after
/// `@run` blocks execute — `collectJniClassEmissions` runs during lowering,
/// before `opts.outputPath` has been set in `@run`.
/// Returns a newly-allocated string; caller owns it.
pub fn injectLoadLibrary(allocator: Allocator, java_source: []const u8, lib_name: []const u8) ![]u8 {
    const marker = " {\n";
    const class_pos = std.mem.indexOf(u8, java_source, "public class ") orelse return try allocator.dupe(u8, java_source);
    const brace_rel = std.mem.indexOf(u8, java_source[class_pos..], marker) orelse return try allocator.dupe(u8, java_source);
    const insert_at = class_pos + brace_rel + marker.len;
    // Already injected? Skip.
    if (std.mem.indexOf(u8, java_source, "System.loadLibrary(") != null) {
        return try allocator.dupe(u8, java_source);
    }
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, java_source[0..insert_at]);
    try buf.appendSlice(allocator, "    static { System.loadLibrary(\"");
    try buf.appendSlice(allocator, lib_name);
    try buf.appendSlice(allocator, "\"); }\n");
    try buf.appendSlice(allocator, java_source[insert_at..]);
    return try buf.toOwnedSlice(allocator);
}

/// Emit a `.java` source for the given runtime-class decl. Result is
/// heap-allocated through `allocator`; caller owns it.
pub fn emitJavaSource(
    allocator: Allocator,
    fcd: *const ast.RuntimeClassDecl,
    opts: Options,
) EmitError![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    const parts = splitRuntimePath(fcd.runtime_path);
    if (parts.pkg.len > 0) {
        try buf.appendSlice(allocator, "package ");
        try appendDotted(allocator, &buf, parts.pkg);
        try buf.appendSlice(allocator, ";\n\n");
    }

    try buf.appendSlice(allocator, "public class ");
    try buf.appendSlice(allocator, parts.cls);
    if (namesSuperclass(fcd)) {
        const parent = try javaSuperclass(allocator, fcd, opts);
        defer allocator.free(parent);
        try buf.appendSlice(allocator, " extends ");
        try buf.appendSlice(allocator, parent);
    }

    // Named `implements = .[…]` on `@JniClass` becomes Java `implements`
    // clauses on the class header. Aliases resolve through the class registry
    // the same way `extends =` does — an unmapped alias passes through
    // verbatim (useful for referring to built-in JVM interfaces without
    // declaring them).
    var first_iface = true;
    for (fcd.members) |m| switch (m) {
        .implements => |alias| {
            try buf.appendSlice(allocator, if (first_iface) " implements " else ", ");
            first_iface = false;
            if (opts.classes) |reg| {
                if (reg.get(alias)) |path| {
                    try appendDotted(allocator, &buf, path);
                    continue;
                }
            }
            try buf.appendSlice(allocator, alias);
        },
        else => {},
    };

    try buf.appendSlice(allocator, " {\n");

    if (opts.lib_name) |ln| {
        try buf.appendSlice(allocator, "    static { System.loadLibrary(\"");
        try buf.appendSlice(allocator, ln);
        try buf.appendSlice(allocator, "\"); }\n");
    }

    // Fields. `name: Type;` body items render as private Java fields —
    // primitive types pass through, pointer types resolve to fully
    // qualified Java class names via the class registry.
    for (fcd.members) |m| switch (m) {
        .field => |fd| {
            try buf.appendSlice(allocator, "    private ");
            try emitJavaType(allocator, &buf, fd.field_type, opts);
            try buf.append(allocator, ' ');
            try buf.appendSlice(allocator, fd.name);
            try buf.appendSlice(allocator, ";\n");
        },
        else => {},
    };

    for (fcd.members) |m| switch (m) {
        .method => |md| {
            if (md.body != null) continue;
            if (!md.is_static or !std.mem.eql(u8, md.name, "new")) continue;
            try emitConstructor(allocator, &buf, parts.cls, md, opts);
        },
        else => {},
    };

    // Two passes: @Override stubs + native delegate; then the native
    // declarations.
    for (fcd.members) |m| switch (m) {
        .method => |md| {
            if (md.body == null) continue;
            if (md.is_static) continue; // static natives are not emitted
            try emitOverride(allocator, &buf, md, opts);
        },
        else => {},
    };

    for (fcd.members) |m| switch (m) {
        .method => |md| {
            if (md.body == null) continue;
            if (md.is_static) continue;
            try emitNativeDecl(allocator, &buf, md, opts);
        },
        else => {},
    };

    try buf.appendSlice(allocator, "}\n");
    return buf.toOwnedSlice(allocator);
}

/// The Java superclass of the class `fcd` declares, fully qualified and owned
/// by the caller: its `extends = Alias`, resolved through the class registry
/// (an unmapped alias passes verbatim); else `opts.main_extends` for a
/// `main = true` class; else `java.lang.Object`.
pub fn javaSuperclass(allocator: Allocator, fcd: *const ast.RuntimeClassDecl, opts: Options) EmitError![]u8 {
    for (fcd.members) |m| switch (m) {
        .extends => |alias| {
            if (opts.classes) |reg| {
                if (reg.get(alias)) |path| return runtimePathToJavaName(allocator, path);
            }
            return allocator.dupe(u8, alias);
        },
        else => {},
    };
    return allocator.dupe(u8, if (fcd.is_main) opts.main_extends else "java.lang.Object");
}

/// The class header names its superclass: a `main = true` class or one that
/// writes `extends = Alias`.
fn namesSuperclass(fcd: *const ast.RuntimeClassDecl) bool {
    if (fcd.is_main) return true;
    for (fcd.members) |m| if (m == .extends) return true;
    return false;
}

const PathParts = struct { pkg: []const u8, cls: []const u8 };

fn splitRuntimePath(runtime_path: []const u8) PathParts {
    const last_slash = std.mem.lastIndexOfScalar(u8, runtime_path, '/') orelse {
        return .{ .pkg = "", .cls = runtime_path };
    };
    return .{
        .pkg = runtime_path[0..last_slash],
        .cls = runtime_path[last_slash + 1 ..],
    };
}

fn appendDotted(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    slash_path: []const u8,
) EmitError!void {
    // `/` and `$` both become `.` in Java source: `android/view/SurfaceHolder$Callback`
    // → `android.view.SurfaceHolder.Callback`. The `$` form is the JNI-descriptor
    // / class-file shape for nested classes; Java source uses `.` for both.
    for (slash_path) |c| {
        try buf.append(allocator, if (c == '/' or c == '$') '.' else c);
    }
}

fn runtimePathToJavaName(allocator: Allocator, slash_path: []const u8) EmitError![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try appendDotted(allocator, &buf, slash_path);
    return buf.toOwnedSlice(allocator);
}

fn emitConstructor(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    cls: []const u8,
    md: ast.RuntimeMethodDecl,
    opts: Options,
) EmitError!void {
    try buf.appendSlice(allocator, "    public ");
    try buf.appendSlice(allocator, cls);
    try buf.append(allocator, '(');
    try emitJavaParamList(allocator, buf, md, null, opts);
    try buf.appendSlice(allocator, ") {\n        super(");
    try emitJavaArgList(allocator, buf, md);
    try buf.appendSlice(allocator, ");\n    }\n");
}

fn emitOverride(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    md: ast.RuntimeMethodDecl,
    opts: Options,
) EmitError!void {
    // The Java @Override only calls the native delegate. `super.<method>(...)`
    // is NOT injected — if the user wants to invoke the supertype's
    // implementation (e.g. `super.onCreate(b)` for an Activity lifecycle hook
    // that requires it) they call super from the sx-side body via JNI
    // dispatch. This keeps the emitter free of "is this an interface method
    // or a supertype override?" guesswork and matches the sx principle of
    // user-space code expressing the dispatch.
    if (md.jni_annotation) |annotation| {
        try buf.appendSlice(allocator, "    @");
        try buf.appendSlice(allocator, annotation);
        try buf.appendSlice(allocator, "\n    public ");
    } else {
        try buf.appendSlice(allocator, "    @Override\n    public ");
    }
    const sig = try descriptorSignature(allocator, md);
    defer if (sig) |s| s.deinit(allocator);
    try emitJavaReturnType(allocator, buf, md.return_type, sig, opts);
    try buf.append(allocator, ' ');
    try buf.appendSlice(allocator, md.name);
    try buf.append(allocator, '(');
    try emitJavaParamList(allocator, buf, md, sig, opts);
    // The Java side is a pass-through: it returns what the delegate gives.
    try buf.appendSlice(allocator, ") {\n        ");
    if (givesResult(md.return_type)) try buf.appendSlice(allocator, "return ");
    try buf.appendSlice(allocator, "sx_");
    try buf.appendSlice(allocator, md.name);
    try buf.append(allocator, '(');
    try emitJavaArgList(allocator, buf, md);
    try buf.appendSlice(allocator, ");\n    }\n");
}

fn emitNativeDecl(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    md: ast.RuntimeMethodDecl,
    opts: Options,
) EmitError!void {
    const sig = try descriptorSignature(allocator, md);
    defer if (sig) |s| s.deinit(allocator);
    try buf.appendSlice(allocator, "    private native ");
    try emitJavaReturnType(allocator, buf, md.return_type, sig, opts);
    try buf.appendSlice(allocator, " sx_");
    try buf.appendSlice(allocator, md.name);
    try buf.append(allocator, '(');
    try emitJavaParamList(allocator, buf, md, sig, opts);
    try buf.appendSlice(allocator, ");\n");
}

fn emitJavaReturnType(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    ret: ?*ast.Node,
    sig: ?Signature,
    opts: Options,
) EmitError!void {
    if (sig) |s| {
        try buf.appendSlice(allocator, s.ret);
        return;
    }
    if (ret == null) {
        try buf.appendSlice(allocator, "void");
        return;
    }
    try emitJavaType(allocator, buf, ret.?, opts);
}

fn emitJavaParamList(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    md: ast.RuntimeMethodDecl,
    sig: ?Signature,
    opts: Options,
) EmitError!void {
    const start: usize = if (md.is_static) 0 else 1; // skip self
    for (md.params[start..], 0..) |p, i| {
        if (i > 0) try buf.appendSlice(allocator, ", ");
        if (sig) |s| {
            try buf.appendSlice(allocator, s.params[i]);
        } else {
            try emitJavaType(allocator, buf, p, opts);
        }
        try buf.append(allocator, ' ');
        try buf.appendSlice(allocator, md.param_names[start + i]);
    }
}

fn emitJavaArgList(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    md: ast.RuntimeMethodDecl,
) EmitError!void {
    const start: usize = if (md.is_static) 0 else 1;
    for (md.param_names[start..], 0..) |name, i| {
        if (i > 0) try buf.appendSlice(allocator, ", ");
        try buf.appendSlice(allocator, name);
    }
}

fn emitJavaType(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    type_node: *ast.Node,
    opts: Options,
) EmitError!void {
    switch (type_node.data) {
        .type_expr => |te| {
            const name = javaPrimitiveName(te.name) orelse return EmitError.UnsupportedType;
            try buf.appendSlice(allocator, name);
        },
        .pointer_type_expr => |ptr| {
            const inner = ptr.pointee_type;
            if (inner.data != .type_expr) return EmitError.UnsupportedType;
            const target_name = inner.data.type_expr.name;
            if (std.mem.eql(u8, target_name, "void")) {
                try buf.appendSlice(allocator, "Object");
                return;
            }
            if (opts.classes) |reg| {
                if (reg.get(target_name)) |path| {
                    try appendDotted(allocator, buf, path);
                    return;
                }
            }
            // Unknown alias — passed through dotted as best-effort; sema
            // catches this earlier.
            try appendDotted(allocator, buf, target_name);
        },
        else => return EmitError.UnsupportedType,
    }
}

/// The Java types a method descriptor names: one for each parameter, and
/// the return type. Each is the caller's.
pub const Signature = struct {
    params: []const []const u8,
    ret: []const u8,

    pub fn deinit(self: Signature, allocator: Allocator) void {
        for (self.params) |p| allocator.free(p);
        allocator.free(self.params);
        allocator.free(self.ret);
    }
};

/// The Java types of the method `md` from its
/// `@JniMethod(descriptor = "(…)R")`; null for a method that gives none.
/// The descriptor names, for each parameter and for the result, the Java
/// type that the sx type passes as: the primitive of an sx primitive (`int`
/// for `i32`), an object or an array for a pointer, and `V` where the method
/// gives no result.
pub fn descriptorSignature(allocator: Allocator, md: ast.RuntimeMethodDecl) EmitError!?Signature {
    const desc = md.jni_descriptor_override orelse return null;
    const start: usize = if (md.is_static) 0 else 1;
    if (desc.len == 0 or desc[0] != '(' or md.params.len < start) return EmitError.BadDescriptor;
    var params: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (params.items) |p| allocator.free(p);
        params.deinit(allocator);
    }
    var at: usize = 1;
    for (md.params[start..]) |param| {
        try params.append(allocator, try descriptorJavaType(allocator, desc, &at, param, false));
    }
    if (at >= desc.len or desc[at] != ')') return EmitError.BadDescriptor;
    at += 1;
    const ret = try descriptorJavaType(allocator, desc, &at, md.return_type, true);
    errdefer allocator.free(ret);
    if (at != desc.len) return EmitError.BadDescriptor;
    return .{ .params = try params.toOwnedSlice(allocator), .ret = ret };
}

/// The Java type of the field descriptor at `desc[at.*..]`, which `at` steps
/// past: `I` is `int`, `[B` is `byte[]`, `Ljava/lang/String;` is
/// `java.lang.String`. `V` is a type only where `is_return`. The type is the
/// one that the sx type `sx` passes as.
fn descriptorJavaType(allocator: Allocator, desc: []const u8, at: *usize, sx: ?*const ast.Node, is_return: bool) EmitError![]u8 {
    var dims: usize = 0;
    while (at.* < desc.len and desc[at.*] == '[') : (at.* += 1) dims += 1;
    if (at.* >= desc.len) return EmitError.BadDescriptor;
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    const ch = desc[at.*];
    at.* += 1;
    switch (ch) {
        'L' => {
            const end = std.mem.indexOfScalarPos(u8, desc, at.*, ';') orelse return EmitError.BadDescriptor;
            if (end == at.*) return EmitError.BadDescriptor;
            try appendDotted(allocator, &buf, desc[at.*..end]);
            at.* = end + 1;
        },
        'V' => {
            if (!is_return or dims > 0 or givesResult(sx)) return EmitError.BadDescriptor;
            try buf.appendSlice(allocator, "void");
        },
        else => try buf.appendSlice(allocator, switch (ch) {
            'Z' => "boolean",
            'B' => "byte",
            'C' => "char",
            'S' => "short",
            'I' => "int",
            'J' => "long",
            'F' => "float",
            'D' => "double",
            else => return EmitError.BadDescriptor,
        }),
    }
    if (ch == 'L' or dims > 0) {
        const t = sx orelse return EmitError.BadDescriptor;
        if (t.data != .pointer_type_expr) return EmitError.BadDescriptor;
    } else if (ch != 'V') {
        const t = sx orelse return EmitError.BadDescriptor;
        if (t.data != .type_expr) return EmitError.BadDescriptor;
        const primitive = javaPrimitiveName(t.data.type_expr.name) orelse return EmitError.BadDescriptor;
        if (!std.mem.eql(u8, primitive, buf.items)) return EmitError.BadDescriptor;
    }
    for (0..dims) |_| try buf.appendSlice(allocator, "[]");
    return buf.toOwnedSlice(allocator);
}

/// Whether a method of the sx return type `ret` gives a result: one with no
/// return type, or `-> void`, gives none.
fn givesResult(ret: ?*const ast.Node) bool {
    const t = ret orelse return false;
    return !(t.data == .type_expr and std.mem.eql(u8, t.data.type_expr.name, "void"));
}

fn javaPrimitiveName(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "void")) return "void";
    if (std.mem.eql(u8, name, "bool")) return "boolean";
    if (std.mem.eql(u8, name, "i8")) return "byte";
    if (std.mem.eql(u8, name, "u8")) return "byte";
    if (std.mem.eql(u8, name, "i16")) return "short";
    if (std.mem.eql(u8, name, "u16")) return "char";
    if (std.mem.eql(u8, name, "i32")) return "int";
    if (std.mem.eql(u8, name, "i64")) return "long";
    if (std.mem.eql(u8, name, "f32")) return "float";
    if (std.mem.eql(u8, name, "f64")) return "double";
    return null;
}
