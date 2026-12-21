// The Java source emitted from `RuntimeClassDecl` AST nodes:
// package split, class header, @Override delegate pattern, primitive
// type mapping, cross-class refs through the runtime_class registry.

const std = @import("std");
const ast = @import("../ast.zig");
const emit = @import("jni_java_emit.zig");

const Node = ast.Node;

fn makeTypeExpr(allocator: std.mem.Allocator, name: []const u8) !*Node {
    const node = try allocator.create(Node);
    node.* = .{
        .span = .{ .start = 0, .end = 0 },
        .data = .{ .type_expr = .{ .name = name } },
    };
    return node;
}

fn makePointer(allocator: std.mem.Allocator, pointee: *Node) !*Node {
    const node = try allocator.create(Node);
    node.* = .{
        .span = .{ .start = 0, .end = 0 },
        .data = .{ .pointer_type_expr = .{ .pointee_type = pointee } },
    };
    return node;
}

/// Marker for "method has a body" — emitJavaSource only checks
/// `body != null`. The actual node contents are unused.
fn makeBodyMarker(allocator: std.mem.Allocator) !*Node {
    const node = try allocator.create(Node);
    node.* = .{
        .span = .{ .start = 0, .end = 0 },
        .data = .{ .block = .{ .stmts = &.{} } },
    };
    return node;
}

test "a View subclass declares its constructor and its overrides" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const ctx_ty = try makePointer(aa, try makeTypeExpr(aa, "Context"));
    const info_ty = try makePointer(aa, try makeTypeExpr(aa, "EditorInfo"));
    const conn_ty = try makePointer(aa, try makeTypeExpr(aa, "InputConnection"));
    const bool_ty = try makeTypeExpr(aa, "bool");
    const body = try makeBodyMarker(aa);

    var registry = std.StringHashMap([]const u8).init(a);
    defer registry.deinit();
    try registry.put("SurfaceView", "android/view/SurfaceView");
    try registry.put("Context", "android/content/Context");
    try registry.put("EditorInfo", "android/view/inputmethod/EditorInfo");
    try registry.put("InputConnection", "android/view/inputmethod/InputConnection");

    const fcd: ast.RuntimeClassDecl = .{
        .name = "SxTextView",
        .runtime_path = "co/example/sxtext/SxTextView",
        .runtime = .jni_class,
        .members = &.{
            .{ .extends = "SurfaceView" },
            .{ .method = .{
                .name = "new",
                .params = &.{ctx_ty},
                .param_names = &.{"ctx"},
                .return_type = self_ty,
                .is_static = true,
            } },
            .{ .method = .{
                .name = "onCheckIsTextEditor",
                .params = &.{self_ty},
                .param_names = &.{"self"},
                .return_type = bool_ty,
                .body = body,
            } },
            .{ .method = .{
                .name = "onCreateInputConnection",
                .params = &.{ self_ty, info_ty },
                .param_names = &.{ "self", "info" },
                .return_type = conn_ty,
                .body = body,
            } },
        },
    };

    const out = try emit.emitJavaSource(a, &fcd, .{ .classes = &registry });
    defer a.free(out);

    const expected =
        \\package co.example.sxtext;
        \\
        \\public class SxTextView extends android.view.SurfaceView {
        \\    public SxTextView(android.content.Context ctx) {
        \\        super(ctx);
        \\    }
        \\    @Override
        \\    public boolean onCheckIsTextEditor() {
        \\        return sx_onCheckIsTextEditor();
        \\    }
        \\    @Override
        \\    public android.view.inputmethod.InputConnection onCreateInputConnection(android.view.inputmethod.EditorInfo info) {
        \\        return sx_onCreateInputConnection(info);
        \\    }
        \\    private native boolean sx_onCheckIsTextEditor();
        \\    private native android.view.inputmethod.InputConnection sx_onCreateInputConnection(android.view.inputmethod.EditorInfo info);
        \\}
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "a class neither main nor extending anything extends Object" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const body = try makeBodyMarker(aa);

    const fcd: ast.RuntimeClassDecl = .{
        .name = "SxTask",
        .runtime_path = "co/example/SxTask",
        .runtime = .jni_class,
        .members = &.{
            .{ .implements = "java.lang.Runnable" },
            .{ .method = .{
                .name = "run",
                .params = &.{self_ty},
                .param_names = &.{"self"},
                .return_type = null,
                .body = body,
            } },
        },
    };
    const out = try emit.emitJavaSource(a, &fcd, .{});
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "public class SxTask implements java.lang.Runnable {") != null);
}

test "void onCreate(Bundle) with default Activity superclass" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const bundle_ty = try makePointer(aa, try makeTypeExpr(aa, "Bundle"));
    const body = try makeBodyMarker(aa);

    var registry = std.StringHashMap([]const u8).init(a);
    defer registry.deinit();
    try registry.put("Bundle", "android/os/Bundle");

    const member: ast.RuntimeClassMember = .{ .method = .{
        .name = "onCreate",
        .params = &.{ self_ty, bundle_ty },
        .param_names = &.{ "self", "b" },
        .return_type = null,
        .body = body,
    } };
    const fcd: ast.RuntimeClassDecl = .{
        .name = "SxApp",
        .runtime_path = "co/swipelab/sx_runtime/SxNativeActivity",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{member},
    };

    const out = try emit.emitJavaSource(a, &fcd, .{ .classes = &registry });
    defer a.free(out);

    const expected =
        \\package co.swipelab.sx_runtime;
        \\
        \\public class SxNativeActivity extends android.app.Activity {
        \\    @Override
        \\    public void onCreate(android.os.Bundle b) {
        \\        sx_onCreate(b);
        \\    }
        \\    private native void sx_onCreate(android.os.Bundle b);
        \\}
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "primitive params" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const bool_ty = try makeTypeExpr(aa, "bool");
    const body = try makeBodyMarker(aa);

    const member: ast.RuntimeClassMember = .{ .method = .{
        .name = "onWindowFocusChanged",
        .params = &.{ self_ty, bool_ty },
        .param_names = &.{ "self", "hasFocus" },
        .return_type = null,
        .body = body,
    } };
    const fcd: ast.RuntimeClassDecl = .{
        .name = "Sx",
        .runtime_path = "co/sample/Sx",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{member},
    };
    const out = try emit.emitJavaSource(a, &fcd, .{});
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "public void onWindowFocusChanged(boolean hasFocus)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "super.onWindowFocusChanged") == null); // emitter never injects super
    try std.testing.expect(std.mem.indexOf(u8, out, "sx_onWindowFocusChanged(hasFocus);") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "private native void sx_onWindowFocusChanged(boolean hasFocus);") != null);
}

test "a method with an annotation carries it in place of @Override" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const string_ty = try makePointer(aa, try makeTypeExpr(aa, "JString"));
    const body = try makeBodyMarker(aa);

    var registry = std.StringHashMap([]const u8).init(a);
    defer registry.deinit();
    try registry.put("JString", "java/lang/String");

    const member: ast.RuntimeClassMember = .{ .method = .{
        .name = "postMessage",
        .params = &.{ self_ty, string_ty },
        .param_names = &.{ "self", "message" },
        .return_type = null,
        .jni_annotation = "android.webkit.JavascriptInterface",
        .body = body,
    } };
    const fcd: ast.RuntimeClassDecl = .{
        .name = "Bridge",
        .runtime_path = "co/sample/Bridge",
        .runtime = .jni_class,
        .members = &.{member},
    };
    const out = try emit.emitJavaSource(a, &fcd, .{ .classes = &registry });
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "    @android.webkit.JavascriptInterface\n    public void postMessage(java.lang.String message) {\n        sx_postMessage(message);\n    }\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "@Override") == null);
}

test "a method's descriptor gives its Java types, arrays included" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const int_ty = try makeTypeExpr(aa, "i32");
    const object_ty = try makePointer(aa, try makeTypeExpr(aa, "void"));
    const body = try makeBodyMarker(aa);

    const member: ast.RuntimeClassMember = .{ .method = .{
        .name = "onRequestPermissionsResult",
        .params = &.{ self_ty, int_ty, object_ty, object_ty },
        .param_names = &.{ "self", "requestCode", "permissions", "grantResults" },
        .return_type = null,
        .jni_descriptor_override = "(I[Ljava/lang/String;[I)V",
        .body = body,
    } };
    const fcd: ast.RuntimeClassDecl = .{
        .name = "SxApp",
        .runtime_path = "co/sample/SxApp",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{member},
    };
    const out = try emit.emitJavaSource(a, &fcd, .{});
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "    @Override\n    public void onRequestPermissionsResult(int requestCode, java.lang.String[] permissions, int[] grantResults) {\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "private native void sx_onRequestPermissionsResult(int requestCode, java.lang.String[] permissions, int[] grantResults);") != null);

    const short: ast.RuntimeClassMember = .{ .method = .{
        .name = "onBufferReceived",
        .params = &.{ self_ty, object_ty },
        .param_names = &.{ "self", "buffer" },
        .return_type = null,
        .jni_descriptor_override = "([B[B)V",
        .body = body,
    } };
    const mismatched: ast.RuntimeClassDecl = .{
        .name = "SxListener",
        .runtime_path = "co/sample/SxListener",
        .runtime = .jni_class,
        .members = &.{short},
    };
    try std.testing.expectError(emit.EmitError.BadDescriptor, emit.emitJavaSource(a, &mismatched, .{}));
}

test "a descriptor names the Java type that each parameter and the result pass as" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const int_ty = try makeTypeExpr(aa, "i32");
    const bool_ty = try makeTypeExpr(aa, "bool");
    const object_ty = try makePointer(aa, try makeTypeExpr(aa, "void"));
    const body = try makeBodyMarker(aa);

    const key_down: ast.RuntimeClassMember = .{ .method = .{
        .name = "onKeyDown",
        .params = &.{ self_ty, int_ty, object_ty },
        .param_names = &.{ "self", "keyCode", "event" },
        .return_type = bool_ty,
        .jni_descriptor_override = "(ILandroid/view/KeyEvent;)Z",
        .body = body,
    } };
    const fcd: ast.RuntimeClassDecl = .{
        .name = "SxApp",
        .runtime_path = "co/sample/SxApp",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{key_down},
    };
    const out = try emit.emitJavaSource(a, &fcd, .{});
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "    public boolean onKeyDown(int keyCode, android.view.KeyEvent event) {\n        return sx_onKeyDown(keyCode, event);\n    }\n") != null);

    const mismatches = [_]struct { params: []const *Node, ret: ?*Node, descriptor: []const u8 }{
        .{ .params = &.{ self_ty, int_ty }, .ret = null, .descriptor = "(I)Z" },
        .{ .params = &.{ self_ty, int_ty }, .ret = null, .descriptor = "(J)V" },
        .{ .params = &.{ self_ty, object_ty }, .ret = null, .descriptor = "(I)V" },
    };
    for (mismatches) |m| {
        const member: ast.RuntimeClassMember = .{ .method = .{
            .name = "onEvent",
            .params = m.params,
            .param_names = &.{ "self", "value" },
            .return_type = m.ret,
            .jni_descriptor_override = m.descriptor,
            .body = body,
        } };
        const listener: ast.RuntimeClassDecl = .{
            .name = "SxListener",
            .runtime_path = "co/sample/SxListener",
            .runtime = .jni_class,
            .members = &.{member},
        };
        try std.testing.expectError(emit.EmitError.BadDescriptor, emit.emitJavaSource(a, &listener, .{}));
    }
}

test "a method of return type void calls its delegate with no return" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const bundle_ty = try makePointer(aa, try makeTypeExpr(aa, "void"));
    const void_ty = try makeTypeExpr(aa, "void");
    const body = try makeBodyMarker(aa);

    const member: ast.RuntimeClassMember = .{ .method = .{
        .name = "onCreate",
        .params = &.{ self_ty, bundle_ty },
        .param_names = &.{ "self", "b" },
        .return_type = void_ty,
        .body = body,
    } };
    const fcd: ast.RuntimeClassDecl = .{
        .name = "SxApp",
        .runtime_path = "co/sample/SxApp",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{member},
    };
    const out = try emit.emitJavaSource(a, &fcd, .{});
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "    public void onCreate(Object b) {\n        sx_onCreate(b);\n    }\n") != null);
}

test "declaration-only methods are skipped" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const body = try makeBodyMarker(aa);

    // One bodied (override), one declaration-only (calls inherited).
    const bodied: ast.RuntimeClassMember = .{ .method = .{
        .name = "onCreate",
        .params = &.{self_ty},
        .param_names = &.{"self"},
        .return_type = null,
        .body = body,
    } };
    const decl_only: ast.RuntimeClassMember = .{
        .method = .{
            .name = "finish",
            .params = &.{self_ty},
            .param_names = &.{"self"},
            .return_type = null,
            .body = null, // sx-side just *calls* this; Java's NativeActivity.finish() provides it
        },
    };

    const fcd: ast.RuntimeClassDecl = .{
        .name = "Sx",
        .runtime_path = "co/example/Sx",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{ bodied, decl_only },
    };
    const out = try emit.emitJavaSource(a, &fcd, .{});
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "sx_onCreate") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "sx_finish") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "void finish(") == null);
}

test "extends = Alias resolves through class registry" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const body = try makeBodyMarker(aa);

    const extends_member: ast.RuntimeClassMember = .{ .extends = "MyParent" };
    const method_member: ast.RuntimeClassMember = .{ .method = .{
        .name = "onCreate",
        .params = &.{self_ty},
        .param_names = &.{"self"},
        .return_type = null,
        .body = body,
    } };

    var registry = std.StringHashMap([]const u8).init(a);
    defer registry.deinit();
    try registry.put("MyParent", "co/example/MyParentActivity");

    const fcd: ast.RuntimeClassDecl = .{
        .name = "Sx",
        .runtime_path = "co/example/Sx",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{ extends_member, method_member },
    };
    const out = try emit.emitJavaSource(a, &fcd, .{ .classes = &registry });
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "extends co.example.MyParentActivity") != null);
}

test "default-package class (no slash in runtime_path)" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const body = try makeBodyMarker(aa);

    const member: ast.RuntimeClassMember = .{ .method = .{
        .name = "onCreate",
        .params = &.{self_ty},
        .param_names = &.{"self"},
        .return_type = null,
        .body = body,
    } };
    const fcd: ast.RuntimeClassDecl = .{
        .name = "Sx",
        .runtime_path = "SxNoPackage",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{member},
    };
    const out = try emit.emitJavaSource(a, &fcd, .{});
    defer a.free(out);

    // No `package ...;` line when the runtime path has no slashes.
    try std.testing.expect(std.mem.indexOf(u8, out, "package ") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "public class SxNoPackage") != null);
}

test "lib_name renders System.loadLibrary static init block" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const body = try makeBodyMarker(aa);
    const method: ast.RuntimeClassMember = .{ .method = .{
        .name = "onCreate",
        .params = &.{self_ty},
        .param_names = &.{"self"},
        .return_type = null,
        .body = body,
    } };

    const fcd: ast.RuntimeClassDecl = .{
        .name = "SxApp",
        .runtime_path = "co/example/SxApp",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{method},
    };

    const out = try emit.emitJavaSource(a, &fcd, .{ .lib_name = "sxchess" });
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "static { System.loadLibrary(\"sxchess\"); }") != null);

    // Without lib_name the static init is omitted.
    const out2 = try emit.emitJavaSource(a, &fcd, .{});
    defer a.free(out2);
    try std.testing.expect(std.mem.indexOf(u8, out2, "System.loadLibrary") == null);
}

test "field declarations render as private Java fields" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const surface_view_ty = try makePointer(aa, try makeTypeExpr(aa, "SurfaceView"));
    const int_ty = try makeTypeExpr(aa, "i32");
    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const body = try makeBodyMarker(aa);

    const view_field: ast.RuntimeClassMember = .{ .field = .{ .name = "view", .field_type = surface_view_ty } };
    const w_field: ast.RuntimeClassMember = .{ .field = .{ .name = "viewport_w", .field_type = int_ty } };
    const method: ast.RuntimeClassMember = .{ .method = .{
        .name = "onCreate",
        .params = &.{self_ty},
        .param_names = &.{"self"},
        .return_type = null,
        .body = body,
    } };

    var registry = std.StringHashMap([]const u8).init(a);
    defer registry.deinit();
    try registry.put("SurfaceView", "android/view/SurfaceView");

    const fcd: ast.RuntimeClassDecl = .{
        .name = "SxApp",
        .runtime_path = "co/example/SxApp",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{ view_field, w_field, method },
    };
    const out = try emit.emitJavaSource(a, &fcd, .{ .classes = &registry });
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "private android.view.SurfaceView view;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "private int viewport_w;") != null);
}

test "implements = clauses on the class header" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const self_ty = try makePointer(aa, try makeTypeExpr(aa, "Self"));
    const body = try makeBodyMarker(aa);

    // Two interfaces: one resolvable via the registry, one passed through verbatim.
    const impl_a: ast.RuntimeClassMember = .{ .implements = "Callback" };
    const impl_b: ast.RuntimeClassMember = .{ .implements = "java.lang.Runnable" };
    const method: ast.RuntimeClassMember = .{ .method = .{
        .name = "onCreate",
        .params = &.{self_ty},
        .param_names = &.{"self"},
        .return_type = null,
        .body = body,
    } };

    var registry = std.StringHashMap([]const u8).init(a);
    defer registry.deinit();
    try registry.put("Callback", "android/view/SurfaceHolder$Callback");

    const fcd: ast.RuntimeClassDecl = .{
        .name = "SxApp",
        .runtime_path = "co/example/SxApp",
        .runtime = .jni_class,
        .is_main = true,
        .members = &.{ impl_a, impl_b, method },
    };
    const out = try emit.emitJavaSource(a, &fcd, .{ .classes = &registry });
    defer a.free(out);

    // Registry value `android/view/SurfaceHolder$Callback` is emitted in Java
    // *source* form: `/` → `.` and the nested-class `$` → `.`.
    try std.testing.expect(std.mem.indexOf(
        u8,
        out,
        "public class SxApp extends android.app.Activity implements android.view.SurfaceHolder.Callback, java.lang.Runnable {",
    ) != null);
}
