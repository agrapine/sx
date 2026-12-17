const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const mod_mod = @import("../module.zig");
const type_bridge = @import("../type_bridge.zig");
const jni_descriptor = @import("../jni_descriptor.zig");
const jni_java_emit = @import("../jni_java_emit.zig");
const imports = @import("../../imports.zig");
const ObjcLowering = @import("../ffi_objc.zig").ObjcLowering;

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;
const Module = mod_mod.Module;

const lower = @import("../lower.zig");
const Lowering = lower.Lowering;
const Scope = lower.Scope;

fn currentJniEnv(self: *Lowering) ?Ref {
    if (self.jni_env_stack.items.len > self.jni_env_stack_base) {
        return self.jni_env_stack.items[self.jni_env_stack.items.len - 1];
    }
    if (!self.implicit_ctx_enabled or self.current_ctx_ref == Ref.none) return null;
    const ctx_name = self.module.types.internString("Context");
    const ctx_ty = self.module.types.findByName(ctx_name) orelse return null;
    const fl = self.fieldLvaluePtr(self.current_ctx_ref, ctx_ty, "jni") orelse return null;
    return self.builder.load(fl.ptr, fl.ty);
}

/// A JNI dispatch's method arguments are the C-variadic tail of the
/// `Call<Type>Method` or `NewObject` it expands to, which the VM reads with
/// `va_arg`: they are promoted and admitted as any C-variadic tail is.
fn emitJniMsgSend(
    self: *Lowering,
    env: Ref,
    dispatch: inst_mod.JniMsgSend.Dispatch,
    name: Ref,
    sig: Ref,
    args: []Ref,
    ret_ty: TypeId,
) Ref {
    self.promoteCVariadicArgs(args, 0);
    return self.builder.emit(.{ .jni_msg_send = .{
        .env = env,
        .dispatch = dispatch,
        .name = name,
        .sig = sig,
        .args = args,
    } }, ret_ty);
}

/// Intern an Obj-C selector string into a module-scoped `SEL*` slot.
/// First call creates the global; subsequent calls return the same
/// `GlobalId`. emit_llvm.zig walks `module.objc_selector_cache` and
/// synthesizes a constructor that populates each slot via
/// `sel_registerName` exactly once at module load.
///
/// Slot name matches clang's convention: `OBJC_SELECTOR_REFERENCES_<sel>`
/// with `:` replaced by `_` to keep the symbol name valid.
pub fn internObjcSelector(self: *Lowering, sel_str: []const u8) inst_mod.GlobalId {
    if (self.module.lookupObjcSelector(sel_str)) |gid| return gid;

    // Mangle selector: replace colons with underscores. Apple's
    // toolchain does the same (foo:bar: → foo_bar_).
    var mangled = std.ArrayList(u8).empty;
    defer mangled.deinit(self.alloc);
    mangled.appendSlice(self.alloc, "OBJC_SELECTOR_REFERENCES_") catch unreachable;
    for (sel_str) |ch| {
        mangled.append(self.alloc, if (ch == ':') '_' else ch) catch unreachable;
    }
    const slot_name = self.module.types.internString(mangled.items);
    const vptr_ty = self.module.types.ptrTo(.void);
    const gid = self.module.addGlobal(.{
        .name = slot_name,
        .ty = vptr_ty,
        .init_val = .null_val,
        .is_extern = false,
        .is_const = false,
    });
    self.module.appendObjcSelector(sel_str, gid);
    return gid;
}

/// Intern an Obj-C class name into a module-scoped `Class*` slot.
/// First call creates the global; subsequent calls return the same
/// `GlobalId`. emit_llvm.zig walks `module.objc_class_cache` and
/// synthesizes a constructor that populates each slot via
/// `objc_getClass` exactly once at module load.
///
/// Slot name matches clang's convention: `OBJC_CLASSLIST_REFERENCES_<Cls>`.
pub fn internObjcClassObject(self: *Lowering, class_name: []const u8) inst_mod.GlobalId {
    if (self.module.lookupObjcClass(class_name)) |gid| return gid;

    var mangled = std.ArrayList(u8).empty;
    defer mangled.deinit(self.alloc);
    mangled.appendSlice(self.alloc, "OBJC_CLASSLIST_REFERENCES_") catch unreachable;
    mangled.appendSlice(self.alloc, class_name) catch unreachable;
    const slot_name = self.module.types.internString(mangled.items);
    const vptr_ty = self.module.types.ptrTo(.void);
    const gid = self.module.addGlobal(.{
        .name = slot_name,
        .ty = vptr_ty,
        .init_val = .null_val,
        .is_extern = false,
        .is_const = false,
    });
    self.module.appendObjcClass(class_name, gid);
    return gid;
}

/// Lazily declare `sel_registerName(name: *u8) -> *void` as an extern.
/// Cached per Lowering instance so multiple `@ObjcCall` sites share
/// one declaration.
pub fn getSelRegisterNameFid(self: *Lowering) FuncId {
    if (self.sel_register_name_fid) |fid| return fid;
    var params = std.ArrayList(inst_mod.Function.Param).empty;
    const name_str = self.module.types.internString("name");
    const ptr_ty = self.module.types.ptrTo(.u8);
    params.append(self.alloc, .{ .name = name_str, .ty = ptr_ty }) catch unreachable;
    const fn_name = self.module.types.internString("sel_registerName");
    const ret_ty = self.module.types.ptrTo(.void);
    const fid = self.builder.declareExtern(fn_name, params.toOwnedSlice(self.alloc) catch unreachable, ret_ty);
    const func = self.module.getFunctionMut(fid);
    func.call_conv = .c;
    self.sel_register_name_fid = fid;
    self.module.calls_objc_runtime = true;
    return fid;
}

/// An FFI intrinsic's operand takes the expectation its own slot names,
/// never the one the call's result is bound under.
fn lowerFfiOperand(self: *Lowering, node: *const Node, expect: ?TypeId) Ref {
    const saved_tt = self.target_type;
    defer self.target_type = saved_tt;
    self.target_type = expect;
    return self.lowerExpr(node);
}

/// A message argument takes its own type; a bare `null` is a null pointer.
fn lowerFfiArgument(self: *Lowering, node: *const Node) Ref {
    return lowerFfiOperand(self, node, if (node.data == .null_literal) self.module.types.ptrTo(.void) else null);
}

/// Lower `@ObjcCall(T)(recv, "sel:", args...)` to:
///   %sel = call ptr @sel_registerName(<"sel:">)
///   %ret = call <ABI(T)> @objc_msgSend(recv, %sel, args...)
/// Only the (void return, no extra args) form is wired.
pub fn lowerFfiIntrinsicCall(self: *Lowering, fic: *const ast.FfiIntrinsicCall, span: ast.Span) Ref {
    if (fic.kind == .jni_call or fic.kind == .jni_static_call) {
        return self.lowerJniCall(fic, span);
    }

    if (fic.args.len < 2) {
        if (self.diagnostics) |d| {
            d.add(.err, "@ObjcCall requires at least a receiver and a selector", null);
        }
        return self.poison(.unresolved);
    }

    // Resolve the return type from the syntactic slot.
    const ret_ty = self.resolveType(fic.return_type);

    if (fic.args.len < 2) {
        if (self.diagnostics) |d| {
            d.add(.err, "@ObjcCall requires at least a receiver and a selector", null);
        }
        return self.poison(.unresolved);
    }

    // Receiver is a pointer; `null` is nil.
    const recv = lowerFfiOperand(self, fic.args[0], self.module.types.ptrTo(.void));

    // Selector. Literal selectors get interned into a module-
    // scoped `SEL*` slot — emit_llvm.zig tags the slot into
    // `__DATA,__objc_selrefs` so dyld populates it at load time
    // (matches clang's `@selector(...)` lowering exactly).
    // Non-literal selectors keep the per-call `sel_registerName`
    // fallback.
    const sel_arg_node = fic.args[1];
    const vptr_ty = self.module.types.ptrTo(.void);
    const sel = blk: {
        if (sel_arg_node.data == .string_literal) {
            const raw = sel_arg_node.data.string_literal.raw;
            const slot_gid = self.internObjcSelector(raw);
            const slot_ptr = self.builder.emit(.{ .global_addr = slot_gid }, self.module.types.ptrTo(vptr_ty));
            break :blk self.builder.emit(.{ .load = .{ .operand = slot_ptr } }, vptr_ty);
        }
        const sel_ref = lowerFfiOperand(self, sel_arg_node, null);
        const sel_fid = self.getSelRegisterNameFid();
        var sel_args = std.ArrayList(Ref).empty;
        sel_args.append(self.alloc, sel_ref) catch unreachable;
        const sel_owned = sel_args.toOwnedSlice(self.alloc) catch unreachable;
        break :blk self.builder.emit(.{ .call = .{ .callee = sel_fid, .args = sel_owned } }, vptr_ty);
    };

    // Additional args after recv + selector.
    var extra = std.ArrayList(Ref).empty;
    var ai: usize = 2;
    while (ai < fic.args.len) : (ai += 1) {
        extra.append(self.alloc, lowerFfiArgument(self, fic.args[ai])) catch unreachable;
    }
    const extra_owned = extra.toOwnedSlice(self.alloc) catch unreachable;

    return self.builder.emit(.{ .objc_msg_send = .{
        .recv = recv,
        .sel = sel,
        .args = extra_owned,
    } }, ret_ty);
}

pub fn lowerJniCall(self: *Lowering, fic: *const ast.FfiIntrinsicCall, span: ast.Span) Ref {
    // @JniCall(Ret, env, target, "name", "sig", method-args...)
    if (fic.args.len < 4) {
        if (self.diagnostics) |d| {
            d.add(.err, "@JniCall requires env, target, method name, and signature", span);
        }
        return self.poison(.unresolved);
    }

    const ret_ty = self.resolveType(fic.return_type);
    if (!jni_descriptor.isJniReturnTypeSupported(&self.module.types, ret_ty)) {
        if (self.diagnostics) |d| {
            d.addFmt(.err, span, "JNI call returns '{s}', which has no Call<T>Method — JNI scalars are void/bool/i8/u8/i16/u16/i32/i64/f32/f64 and pointers", .{self.formatTypeName(ret_ty)});
        }
        return self.poison(.unresolved);
    }

    const env_ref = lowerFfiOperand(self, fic.args[0], self.module.types.ptrTo(.void));

    const target_idx: usize = 1;
    const name_idx: usize = 2;
    const sig_idx: usize = 3;
    const first_method_arg_idx: usize = 4;

    const target_ref = lowerFfiOperand(self, fic.args[target_idx], self.module.types.ptrTo(.void));
    const name_node = fic.args[name_idx];
    const sig_node = fic.args[sig_idx];
    const name_ref = lowerFfiOperand(self, name_node, null);
    const sig_ref = lowerFfiOperand(self, sig_node, null);

    // Capture the (name, sig) literal content when both args are
    // string literals — emit_llvm uses this as the intern key for
    // the shared `jclass`/`jmethodID` slot pair.
    const cache_key: ?inst_mod.CacheKey = if (name_node.data == .string_literal and sig_node.data == .string_literal)
        inst_mod.CacheKey{
            .class_path = null,
            .name_str = name_node.data.string_literal.raw,
            .sig_str = sig_node.data.string_literal.raw,
        }
    else
        null;

    var extra = std.ArrayList(Ref).empty;
    var ai: usize = first_method_arg_idx;
    while (ai < fic.args.len) : (ai += 1) {
        extra.append(self.alloc, lowerFfiArgument(self, fic.args[ai])) catch unreachable;
    }
    const extra_owned = extra.toOwnedSlice(self.alloc) catch unreachable;

    const dispatch: inst_mod.JniMsgSend.Dispatch = if (fic.kind == .jni_static_call)
        .{ .static = .{ .class = target_ref, .cache_key = cache_key } }
    else
        .{ .instance = .{ .receiver = target_ref, .cache_key = cache_key } };
    return emitJniMsgSend(self, env_ref, dispatch, name_ref, sig_ref, extra_owned, ret_ty);
}

/// The runtime path each declared runtime class binds, by alias: what a
/// JNI descriptor resolves a `*Foo` reference against.
fn jniClassRegistry(self: *Lowering) jni_descriptor.ClassRegistry {
    var registry = jni_descriptor.ClassRegistry.init(self.alloc);
    var it = self.program_index.iterator(.runtime_class);
    while (it.next()) |entry| {
        registry.put(entry.name, entry.value.runtime_path) catch {};
    }
    return registry;
}

/// Lower an `inst.method(args)` call where `inst`'s type is a runtime-class
/// alias declared by `@JniClass("...") { ... }` (or its parallel forms).
/// JNI runtimes lower directly to `jni_msg_send` with a descriptor derived
/// from the method's sx signature; Obj-C / Swift runtimes surface a clear
/// diagnostic instead.
pub fn lowerRuntimeMethodCall(
    self: *Lowering,
    fcd: *const ast.RuntimeClassDecl,
    method_name: []const u8,
    target: Ref,
    method_args: []const Ref,
    span: ast.Span,
) Ref {
    // walk the `extends =` chain when the method isn't
    // declared directly on this fcd. The dispatch target stays
    // the original receiver — objc_msgSend's runtime walks the
    // class hierarchy by isa, so we just need to find ANY
    // ancestor that declared the method (for the selector
    // mangling + signature info). The receiver-class fcd is
    // still used for `*Self` substitution at the dispatch site
    // — the inherited method's *Self should resolve to the
    // child receiver, not the parent.
    const found = self.findRuntimeMethodInChain(fcd, method_name) orelse {
        if (self.diagnostics) |d| {
            d.addFmt(.err, span, "no method '{s}' on runtime class '{s}' (or any `extends =` ancestor)", .{ method_name, fcd.name });
        }
        return self.poison(.unresolved);
    };
    const method = found.method;

    // Obj-C instance dispatch.
    // `inst.method(args)` on an `@ObjcClass` / `@ObjcProtocol`
    // receiver derives a selector from the sx method name (default
    // mangling: split on `_`, each piece becomes a keyword with a
    // trailing `:`; niladic stays verbatim) and lowers to
    // `objc_msg_send`. Both runtime and sx-defined classes flow
    // through the same path — sx-defined classes have their IMPs
    // registered at module-init so `objc_msgSend`
    // finds them. The Swift runtimes still bail.
    if (fcd.runtime == .objc_class or fcd.runtime == .objc_protocol) {
        return self.lowerObjcMethodCall(fcd, method, target, method_args, span);
    }
    if (fcd.runtime != .jni_class and fcd.runtime != .jni_interface) {
        if (self.diagnostics) |d| {
            d.addFmt(.err, span, "method calls on '{s}' runtime not yet supported (Phase 3/4)", .{@tagName(fcd.runtime)});
        }
        return self.poison(.unresolved);
    }

    if (method.is_static) {
        if (self.diagnostics) |d| {
            d.addFmt(.err, span, "'{s}.{s}' is a class method: call it as `{s}.{s}(...)`", .{ found.fcd.name, method.name, found.fcd.name, method.name });
        }
        return self.poison(.unresolved);
    }

    const env_ref = currentJniEnv(self) orelse {
        if (self.diagnostics) |d| {
            d.addFmt(.err, span, "method call on '{s}' requires context.jni (push .{{ jni = env }} or a native @JniClass body)", .{fcd.name});
        }
        return self.poison(.unresolved);
    };

    var registry = jniClassRegistry(self);
    defer registry.deinit();

    const ret_ty = if (method.return_type) |rt| self.resolveType(rt) else .void;
    if (!jni_descriptor.isJniReturnTypeSupported(&self.module.types, ret_ty)) {
        if (self.diagnostics) |d| {
            d.addFmt(.err, span, "JNI method '{s}.{s}' returns '{s}', which has no Call<T>Method — JNI scalars are void/bool/i8/u8/i16/u16/i32/i64/f32/f64 and pointers", .{ fcd.name, method.name, self.formatTypeName(ret_ty) });
        }
        return self.poison(.unresolved);
    }

    // The method's Java signature and its ID belong to the class that
    // declares it, whichever subclass the receiver is.
    const desc_str = jni_descriptor.deriveMethod(self.alloc, .{
        .enclosing_path = found.fcd.runtime_path,
        .classes = &registry,
    }, method) catch |err| {
        if (self.diagnostics) |d| {
            d.addFmt(.err, span, "JNI descriptor derivation failed for '{s}.{s}': {s}", .{ fcd.name, method.name, @errorName(err) });
        }
        return self.poison(.unresolved);
    };

    const name_sid = self.module.types.internString(method_name);
    const name_ref = self.builder.constString(name_sid);
    const sig_sid = self.module.types.internString(desc_str);
    const sig_ref = self.builder.constString(sig_sid);

    const cache_key: inst_mod.CacheKey = .{
        .class_path = found.fcd.runtime_path,
        .name_str = method_name,
        .sig_str = desc_str,
    };

    const args_owned = self.alloc.dupe(Ref, method_args) catch unreachable;
    coerceRuntimeMethodArgs(self, found.fcd, method, args_owned);
    return emitJniMsgSend(self, env_ref, .{ .instance = .{ .receiver = target, .cache_key = cache_key } }, name_ref, sig_ref, args_owned, ret_ty);
}

// Pure Obj-C decision helpers (selector derivation, type-encoding, ARC
// property-kind, class-pointer recognition, state-struct planning) live in
// `ffi_objc.zig` (`ObjcLowering`, a `*Lowering` facade). Reached via
// `self.objc()`. Emission-heavy IMP builders live in lower/objc_class.zig;
// the `lowerObjc*Call` lowering paths are below.

/// Resolve a runtime-class member type, substituting `Self` (and `*Self`)
/// with the runtime class's own struct type. Without this substitution
/// chained calls like `Cls.alloc().init()` see the inner result as a
/// fictitious `Self` struct and the next dispatch lookup fails.
pub fn resolveRuntimeClassMemberType(
    self: *Lowering,
    fcd: *const ast.RuntimeClassDecl,
    type_node: *const ast.Node,
) TypeId {
    if (type_node.data == .type_expr and type_node.data.type_expr.namesSelf()) {
        return self.runtimeClassStructType(fcd);
    }
    if (type_node.data == .pointer_type_expr) {
        const pt = type_node.data.pointer_type_expr;
        if (pt.pointee_type.data == .type_expr and pt.pointee_type.data.type_expr.namesSelf()) {
            return self.module.types.ptrTo(self.runtimeClassStructType(fcd));
        }
    }
    return self.resolveType(type_node);
}

pub fn resolveRuntimeMethodReturnType(
    self: *Lowering,
    fcd: *const ast.RuntimeClassDecl,
    method: ast.RuntimeMethodDecl,
) TypeId {
    const rt = method.return_type orelse return .void;
    return self.resolveRuntimeClassMemberType(fcd, rt);
}

pub fn runtimeClassStructType(self: *Lowering, fcd: *const ast.RuntimeClassDecl) TypeId {
    return self.runtime_class_type_by_name.get(fcd.name).?;
}

/// The opaque type a runtime class's sx name denotes, a nominal slot of its
/// own: a same-named struct, enum or union another module declares keeps a
/// distinct type. Every extern view of the name shares the slot.
pub fn reserveRuntimeClassType(self: *Lowering, fcd: *const ast.RuntimeClassDecl) TypeId {
    const table = &self.module.types;
    const decl_key: *const anyopaque = @ptrCast(fcd);
    if (table.type_decl_tids.get(decl_key)) |ty| return ty;
    const gop = self.runtime_class_type_by_name.getOrPut(fcd.name) catch @panic("out of memory");
    if (!gop.found_existing) {
        const name_id = table.internString(fcd.name);
        gop.value_ptr.* = table.internNominal(.{ .@"struct" = .{ .name = name_id, .fields = &.{} } }, self.shadowNominalId(name_id));
    }
    table.type_decl_tids.put(decl_key, gop.value_ptr.*) catch @panic("out of memory");
    return gop.value_ptr.*;
}

/// The runtime class `ty` is, or points at.
pub fn receiverRuntimeClass(self: *Lowering, ty: TypeId) ?*const ast.RuntimeClassDecl {
    if (ty.isBuiltin()) return null;
    return switch (self.module.types.get(ty)) {
        .pointer => |p| self.program_index.runtimeClassOf(p.pointee),
        else => self.program_index.runtimeClassOf(ty),
    };
}

/// Coerce a runtime-class dispatch's arguments to the method's declared
/// parameter types, through the gate every other call runs. An instance
/// method's leading `*Self` is bound by the receiver, not written at the
/// call site.
fn coerceRuntimeMethodArgs(
    self: *Lowering,
    fcd: *const ast.RuntimeClassDecl,
    method: ast.RuntimeMethodDecl,
    args: []Ref,
) void {
    const start: usize = if (method.is_static) 0 else 1;
    if (method.params.len <= start) return;
    var params = std.ArrayList(Function.Param).empty;
    defer params.deinit(self.alloc);
    for (method.params[start..], start..) |p_node, i| {
        params.append(self.alloc, .{
            .name = self.module.types.internString(method.param_names[i]),
            .ty = self.resolveRuntimeClassMemberType(fcd, p_node),
        }) catch unreachable;
    }
    self.coerceCallArgs(args, params.items);
}

/// Lower `inst.method(args)` on an `@ObjcClass` / `@ObjcProtocol`
/// receiver. The selector is derived by `deriveObjcSelector`; arity
/// is validated against the keyword count produced by the mangling
/// (excluding self). Dispatch then runs through `objc_msg_send`,
/// sharing the cached-SEL slot path with explicit `@ObjcCall`.
pub fn lowerObjcMethodCall(
    self: *Lowering,
    fcd: *const ast.RuntimeClassDecl,
    method: ast.RuntimeMethodDecl,
    target: Ref,
    method_args: []const Ref,
    span: ast.Span,
) Ref {
    const arity = method_args.len;
    const derived = self.objc().deriveObjcSelector(method, arity);

    // Arity validation: the keyword count (number of `:` in the
    // selector) must equal the number of args passed at the call
    // site. For methods using the default mangling rule, a mismatch
    // is an error because the user can fix the sx-side name. For
    // `@ObjcMethod("...")` overrides, the user has deliberately
    // chosen the selector — downgrade to a warning so the build
    // proceeds, but still surface the typo case (Obj-C's runtime
    // doesn't validate colon-vs-arg, so this is the last defense).
    if (arity > 0 and derived.keyword_count != arity) {
        if (self.diagnostics) |d| {
            if (derived.is_override) {
                d.addFmt(
                    .warn,
                    span,
                    "Obj-C selector \"{s}\" (override for '{s}.{s}') has {} keyword(s) but the call passes {} argument(s); the runtime will dispatch but the colon count is inconsistent with the arity — double-check the selector string",
                    .{ derived.sel, fcd.name, method.name, derived.keyword_count, arity },
                );
            } else {
                d.addFmt(
                    .err,
                    span,
                    "Obj-C selector for '{s}.{s}' has {} keyword(s) but the call passes {} argument(s); split the sx method name on '_' so it produces exactly {} keyword(s), or override with `@ObjcMethod(selector = \"...\")`",
                    .{ fcd.name, method.name, derived.keyword_count, arity, arity },
                );
                return self.poison(.unresolved);
            }
        }
    }

    const ret_ty = self.resolveRuntimeMethodReturnType(fcd, method);

    // Cache the SEL slot per (selector-string, module) like
    // `@ObjcCall` does. The mangling produces the literal selector
    // string; we don't need a runtime sel_registerName call at the
    // dispatch site because the global initializer already does it.
    const vptr_ty = self.module.types.ptrTo(.void);
    const slot_gid = self.internObjcSelector(derived.sel);
    const slot_ptr = self.builder.emit(.{ .global_addr = slot_gid }, self.module.types.ptrTo(vptr_ty));
    const sel = self.builder.emit(.{ .load = .{ .operand = slot_ptr } }, vptr_ty);

    const args_owned = self.alloc.dupe(Ref, method_args) catch unreachable;
    coerceRuntimeMethodArgs(self, fcd, method, args_owned);
    return self.builder.emit(.{ .objc_msg_send = .{
        .recv = target,
        .sel = sel,
        .args = args_owned,
    } }, ret_ty);
}

/// Lower `Cls.static_method(args)` on an `@ObjcClass` /
/// `@ObjcProtocol` alias. Loads the class object through the
/// module-scoped cached slot (populated by `objc_getClass` at
/// module-init) and dispatches `objc_msg_send` with the same
/// selector mangling as instance methods.
pub fn lowerObjcStaticCall(
    self: *Lowering,
    fcd: *const ast.RuntimeClassDecl,
    method: ast.RuntimeMethodDecl,
    method_args: []const Ref,
    span: ast.Span,
) Ref {
    const arity = method_args.len;
    const derived = self.objc().deriveObjcSelector(method, arity);

    if (arity > 0 and derived.keyword_count != arity) {
        if (self.diagnostics) |d| {
            if (derived.is_override) {
                d.addFmt(
                    .warn,
                    span,
                    "Obj-C selector \"{s}\" (override for static call '{s}.{s}') has {} keyword(s) but the call passes {} argument(s); the runtime will dispatch but the colon count is inconsistent with the arity — double-check the selector string",
                    .{ derived.sel, fcd.name, method.name, derived.keyword_count, arity },
                );
            } else {
                d.addFmt(
                    .err,
                    span,
                    "Obj-C selector for static call '{s}.{s}' has {} keyword(s) but the call passes {} argument(s); split the sx method name on '_' so it produces exactly {} keyword(s), or override with `@ObjcMethod(selector = \"...\")`",
                    .{ fcd.name, method.name, derived.keyword_count, arity, arity },
                );
                return self.poison(.unresolved);
            }
        }
    }

    const ret_ty = self.resolveRuntimeMethodReturnType(fcd, method);

    const vptr_ty = self.module.types.ptrTo(.void);

    // Load the class object from its module-scoped cached slot.
    // `objc_getClass(<name>)` runs once at module-init via the
    // constructor emit_llvm synthesizes (see `emitObjcClassInit`).
    const class_slot_gid = self.internObjcClassObject(fcd.runtime_path);
    const class_slot_ptr = self.builder.emit(.{ .global_addr = class_slot_gid }, self.module.types.ptrTo(vptr_ty));
    const class_obj = self.builder.emit(.{ .load = .{ .operand = class_slot_ptr } }, vptr_ty);

    // Intercept `Cls.alloc()` for sx-defined classes — emit the
    // inline alloc-and-init sequence using the caller's `context.allocator`
    // instead of going through `objc_msgSend` (which would land in the
    // +alloc IMP and use `kDefaultContext.allocator`). This honors
    // a surrounding `push Context{ allocator = ... }`.
    if (!fcd.is_extern and
        fcd.runtime == .objc_class and
        method_args.len == 0 and
        std.mem.eql(u8, method.name, "alloc"))
    {
        const ctx_addr = if (self.current_ctx_ref != Ref.none)
            self.current_ctx_ref
        else blk: {
            // Fallback: no current ctx (e.g. compiler-internal callers).
            // Use the default context — same as the IMP would.
            const default_ctx_gi = self.program_index.lookup(.global, "kDefaultContext") orelse {
                if (self.diagnostics) |d| {
                    d.addFmt(.err, span, "Cls.alloc() on sx-defined class '{s}': no current context and kDefaultContext missing", .{fcd.name});
                }
                return self.poison(.unresolved);
            };
            break :blk self.builder.emit(.{ .global_addr = default_ctx_gi.id }, vptr_ty);
        };
        const instance = self.emitObjcDefinedAllocAndInit(fcd, class_obj, ctx_addr) orelse return Ref.none;
        // class_createInstance returns *void; bitcast to the method's
        // declared return type (typically `*<Cls>` or `?*<Cls>`) so
        // downstream `let f := Cls.alloc();` binds f at the right type
        // (lowerVarDecl reads the Ref's IR type when no annotation is
        // present). coerceToType is a no-op for ptr→ptr; we need an
        // explicit bitcast IR op to retype the Ref.
        if (ret_ty == vptr_ty) return instance;
        // Optional-wrapped returns (e.g. `-> ?*Cls`): emit optional_wrap.
        if (!ret_ty.isBuiltin()) {
            const ret_info = self.module.types.get(ret_ty);
            if (ret_info == .optional) {
                const inner = ret_info.optional.child;
                const cast = if (inner == vptr_ty)
                    instance
                else
                    self.builder.emit(.{ .bitcast = .{ .operand = instance, .from = vptr_ty, .to = inner } }, inner);
                return self.builder.optionalWrap(cast, ret_ty);
            }
        }
        return self.builder.emit(.{ .bitcast = .{ .operand = instance, .from = vptr_ty, .to = ret_ty } }, ret_ty);
    }

    // Load the SEL from its slot.
    const sel_slot_gid = self.internObjcSelector(derived.sel);
    const sel_slot_ptr = self.builder.emit(.{ .global_addr = sel_slot_gid }, self.module.types.ptrTo(vptr_ty));
    const sel = self.builder.emit(.{ .load = .{ .operand = sel_slot_ptr } }, vptr_ty);

    const args_owned = self.alloc.dupe(Ref, method_args) catch unreachable;
    coerceRuntimeMethodArgs(self, fcd, method, args_owned);
    return self.builder.emit(.{ .objc_msg_send = .{
        .recv = class_obj,
        .sel = sel,
        .args = args_owned,
    } }, ret_ty);
}

/// Lower `Alias.method(args)` where `Alias` is a runtime-class identifier
/// and `method` a class method it declares: an Obj-C class message, a JNI
/// constructor (`new`) or a JNI class method.
pub fn lowerRuntimeStaticCall(
    self: *Lowering,
    fcd: *const ast.RuntimeClassDecl,
    method: ast.RuntimeMethodDecl,
    method_args: []const Ref,
    span: ast.Span,
) Ref {
    // Obj-C static dispatch. `Cls.static_method(args)`
    // on an `@ObjcClass` alias loads the class object through a
    // module-scoped cached slot (populated once per module via
    // `objc_getClass`) and dispatches with the derived selector.
    if (fcd.runtime == .objc_class or fcd.runtime == .objc_protocol) {
        return self.lowerObjcStaticCall(fcd, method, method_args, span);
    }
    if (fcd.runtime != .jni_class and fcd.runtime != .jni_interface) {
        if (self.diagnostics) |d| d.addFmt(.err, span, "static calls on '{s}' runtime not yet supported (Phase 3/4)", .{@tagName(fcd.runtime)});
        return self.poison(.unresolved);
    }
    if (std.mem.eql(u8, method.name, "new")) return lowerJniConstructorCall(self, fcd, method, method_args, span);
    return lowerJniClassMethodCall(self, fcd, method, method_args, span);
}

/// Lower `Alias.new(args)` with `new :: (...) -> *Self;` — JNI constructor
/// dispatch: the alias's class + `GetMethodID("<init>", "(args)V") +
/// NewObject(env, clazz, mid, args...)`. Returns the new jobject.
fn lowerJniConstructorCall(
    self: *Lowering,
    fcd: *const ast.RuntimeClassDecl,
    method: ast.RuntimeMethodDecl,
    method_args: []const Ref,
    span: ast.Span,
) Ref {
    const env_ref = currentJniEnv(self) orelse {
        if (self.diagnostics) |d| d.addFmt(.err, span, "constructor `{s}.new(...)` requires context.jni", .{fcd.name});
        return self.poison(.unresolved);
    };

    var registry = jniClassRegistry(self);
    defer registry.deinit();

    // For `new`, the JNI descriptor's return position is `V` (the
    // constructor returns void; the new jobject comes back from
    // `NewObject` itself). Patch the AST by overriding return_type
    // to null during derivation.
    const m_for_desc: ast.RuntimeMethodDecl = .{
        .name = method.name,
        .params = method.params,
        .param_names = method.param_names,
        .return_type = null,
        .is_static = method.is_static,
        .jni_descriptor_override = method.jni_descriptor_override,
        .body = method.body,
    };

    const descriptor = jni_descriptor.deriveMethod(self.alloc, .{
        .enclosing_path = fcd.runtime_path,
        .classes = &registry,
    }, m_for_desc) catch |err| {
        if (self.diagnostics) |d| d.addFmt(.err, span, "JNI descriptor derivation failed for '{s}.new': {s}", .{ fcd.name, @errorName(err) });
        return self.poison(.unresolved);
    };

    // sx-side return type is `*Self` — a pointer to the runtime-class
    // struct type so method dispatch on the new jobject works
    // (`view := SurfaceView.new(ctx); view.getHolder()`). At LLVM level
    // still ptr; the sx type table is what method resolution consults.
    const ret_ty = self.module.types.ptrTo(self.runtimeClassStructType(fcd));

    const name_sid = self.module.types.internString("<init>");
    const name_ref = self.builder.constString(name_sid);
    const sig_sid = self.module.types.internString(descriptor);
    const sig_ref = self.builder.constString(sig_sid);

    const args_owned = self.alloc.dupe(Ref, method_args) catch unreachable;
    coerceRuntimeMethodArgs(self, fcd, method, args_owned);
    const dispatch: inst_mod.JniMsgSend.Dispatch = .{ .constructor = self.alloc.dupe(u8, fcd.runtime_path) catch fcd.runtime_path };
    return emitJniMsgSend(self, env_ref, dispatch, name_ref, sig_ref, args_owned, ret_ty);
}

/// Lower `Alias.method(args)` for a class method a `@JniClass` /
/// `@JniInterface` declares: `CallStatic<Type>Method` on the alias's class,
/// under the descriptor the declaration derives.
fn lowerJniClassMethodCall(
    self: *Lowering,
    fcd: *const ast.RuntimeClassDecl,
    method: ast.RuntimeMethodDecl,
    method_args: []const Ref,
    span: ast.Span,
) Ref {
    const env_ref = currentJniEnv(self) orelse {
        if (self.diagnostics) |d| d.addFmt(.err, span, "class method call `{s}.{s}(...)` requires context.jni (push .{{ jni = env }} or a native @JniClass body)", .{ fcd.name, method.name });
        return self.poison(.unresolved);
    };

    const ret_ty = self.resolveRuntimeMethodReturnType(fcd, method);
    if (!jni_descriptor.isJniReturnTypeSupported(&self.module.types, ret_ty)) {
        if (self.diagnostics) |d| {
            d.addFmt(.err, span, "JNI method '{s}.{s}' returns '{s}', which has no CallStatic<T>Method — JNI scalars are void/bool/i8/u8/i16/u16/i32/i64/f32/f64 and pointers", .{ fcd.name, method.name, self.formatTypeName(ret_ty) });
        }
        return self.poison(.unresolved);
    }

    var registry = jniClassRegistry(self);
    defer registry.deinit();
    const descriptor = jni_descriptor.deriveMethod(self.alloc, .{
        .enclosing_path = fcd.runtime_path,
        .classes = &registry,
    }, method) catch |err| {
        if (self.diagnostics) |d| d.addFmt(.err, span, "JNI descriptor derivation failed for '{s}.{s}': {s}", .{ fcd.name, method.name, @errorName(err) });
        return self.poison(.unresolved);
    };

    const name_ref = self.builder.constString(self.module.types.internString(method.name));
    const sig_ref = self.builder.constString(self.module.types.internString(descriptor));

    const args_owned = self.alloc.dupe(Ref, method_args) catch unreachable;
    coerceRuntimeMethodArgs(self, fcd, method, args_owned);
    const dispatch: inst_mod.JniMsgSend.Dispatch = .{ .class_static = .{
        .class_path = fcd.runtime_path,
        .name_str = method.name,
        .sig_str = descriptor,
    } };
    return emitJniMsgSend(self, env_ref, dispatch, name_ref, sig_ref, args_owned, ret_ty);
}

/// A runtime-class method and the class whose declaration carries it, the
/// class its `Self` names.
pub const DeclaredMethod = struct { fcd: *const ast.RuntimeClassDecl, method: ast.RuntimeMethodDecl };

/// The method `super.<method_name>(...)` calls from a bodied method of
/// `fcd`: the enclosing method when the names match, else the method of that
/// name `fcd`'s `@JniClass(…) @extern()` parent declares.
pub fn superMethod(self: *Lowering, fcd: *const ast.RuntimeClassDecl, method_name: []const u8) ?DeclaredMethod {
    if (self.current_runtime_method) |em| {
        if (std.mem.eql(u8, em.name, method_name)) return .{ .fcd = fcd, .method = em };
    }
    const parent = for (fcd.members) |m| switch (m) {
        .extends => |alias| if (self.program_index.lookup(.runtime_class, alias)) |pf| break pf else continue,
        else => {},
    } else return null;
    for (parent.members) |pm| switch (pm) {
        .method => |pmd| if (std.mem.eql(u8, pmd.name, method_name)) return .{ .fcd = parent, .method = pmd },
        else => {},
    };
    return null;
}

/// Lower `super.method(args)` inside a sx-defined `@JniClass` bodied
/// method. Resolves the parent class from the enclosing fcd's
/// `extends =` clause (default `android.app.Activity` for a `main = true`
/// class, `java.lang.Object` otherwise)
/// and emits a `JniMsgSend` with `is_nonvirtual=true`, which
/// emit_llvm expands into a parent class + `GetMethodID +
/// CallNonvirtual<T>Method` chain.
///
/// Signature derivation: when `method_name` matches the enclosing
/// method's name (the common case — `super.onCreate(b)` from inside
/// `onCreate :: (self, b)` override), the enclosing method's
/// signature is reused. Other method names require the parent class
/// to be declared via `@JniClass(…) @extern()` so the signature can be
/// looked up.
pub fn lowerSuperCall(
    self: *Lowering,
    method_name: []const u8,
    method_args: []const Ref,
    span: ast.Span,
) Ref {
    const fcd = self.current_runtime_class orelse {
        if (self.diagnostics) |d| d.addFmt(.err, span, "'super' is only valid inside a `@JniClass` method body", .{});
        return self.poison(.unresolved);
    };

    // Resolve parent runtime_path from the fcd's `extends =`, defaulting the
    // way jni_java_emit does.
    var parent_path: []const u8 = if (fcd.is_main) "android/app/Activity" else "java/lang/Object";
    for (fcd.members) |m| switch (m) {
        .extends => |alias| {
            if (self.program_index.lookup(.runtime_class, alias)) |parent_fcd| {
                parent_path = parent_fcd.runtime_path;
            } else {
                parent_path = alias;
            }
            break;
        },
        else => {},
    };

    const declaring = superMethod(self, fcd, method_name) orelse {
        if (self.diagnostics) |d| d.addFmt(.err, span, "no method '{s}' found for `super.{s}(...)` — declare the parent class via `@JniClass(…) @extern()` to make cross-method super calls available", .{ method_name, method_name });
        return self.poison(.unresolved);
    };

    // Derive descriptor against the parent path (used as enclosing_path
    // for `*Self` resolution).
    var registry = jniClassRegistry(self);
    defer registry.deinit();
    const descriptor = jni_descriptor.deriveMethod(self.alloc, .{
        .enclosing_path = parent_path,
        .classes = &registry,
    }, declaring.method) catch |err| {
        if (self.diagnostics) |d| d.addFmt(.err, span, "super-call descriptor derivation failed for '{s}.{s}': {s}", .{ parent_path, method_name, @errorName(err) });
        return self.poison(.unresolved);
    };

    const env_ref = currentJniEnv(self) orelse {
        if (self.diagnostics) |d| d.addFmt(.err, span, "`super.{s}(...)` requires context.jni", .{method_name});
        return self.poison(.unresolved);
    };

    // `self` is the first param of the synthesized `Java_*` fn. Bound
    // in scope as `self` by synthesizeJniClassStub.
    const self_binding = if (self.scope) |s| s.lookup("self") else null;
    const self_ref = if (self_binding) |b| (if (b.is_alloca) self.builder.load(b.ref, b.ty) else b.ref) else Ref.none;

    const name_sid = self.module.types.internString(method_name);
    const name_ref = self.builder.constString(name_sid);
    const sig_sid = self.module.types.internString(descriptor);
    const sig_ref = self.builder.constString(sig_sid);

    const ret_ty = if (declaring.method.return_type) |rt| self.resolveType(rt) else .void;

    const args_owned = self.alloc.dupe(Ref, method_args) catch unreachable;
    coerceRuntimeMethodArgs(self, declaring.fcd, declaring.method, args_owned);
    const dispatch: inst_mod.JniMsgSend.Dispatch = .{ .nonvirtual = .{
        .receiver = self_ref,
        .class_path = self.alloc.dupe(u8, parent_path) catch parent_path,
    } };
    return emitJniMsgSend(self, env_ref, dispatch, name_ref, sig_ref, args_owned, ret_ty);
}

// ── Runtime-class registration ──────────────────────────────────

/// Register a runtime-class declaration. The alias goes into the program
/// index's `.runtime_class` facet, and its type (`reserveRuntimeClassType`)
/// selects the class for method dispatch.
///
/// sx-defined Obj-C classes (no `@extern`, runtime == .objc_class)
/// also land in `module.objc_defined_class_cache` in declaration
/// order AND have their bodied methods registered into `fn_ast_map`
/// under qualified names `<ClassName>.<methodName>`. Lazy lowering
/// then handles the body via the standard path; `*Self` is
/// substituted to `*<ClassName>State` during body lowering
pub fn registerRuntimeClassDecl(self: *Lowering, fcd: *const ast.RuntimeClassDecl) void {
    upsertRuntimeClass(self, fcd.name, fcd);
    const id = self.program_index.nameIndex(.runtime_class).get(fcd.name) orelse return;
    self.program_index.bindRuntimeClassType(self.reserveRuntimeClassType(fcd), id);
    if (!fcd.is_extern and fcd.runtime == .jni_class) {
        self.module.jni_defined_classes.put(fcd.runtime_path, {}) catch @panic("out of memory");
    }
    if (!fcd.is_extern and fcd.runtime == .objc_class) {
        if (self.module.lookupObjcDefinedClass(fcd.name) == null) {
            self.module.appendObjcDefinedClass(fcd.name, fcd);
            // resolve the `extends =` alias to the actual
            // Obj-C runtime class name. `extends = NSObjectBase`
            // where NSObjectBase is aliased to "NSObject" must
            // pass "NSObject" to objc_allocateClassPair, otherwise
            // the runtime's class-hierarchy link is broken and
            // inherited-method dispatch fails.
            self.module.setObjcDefinedClassParent(fcd.name, self.resolveObjcParentName(fcd));
            // Per-class ivar handle global. The class-pair
            // init constructor (emit_llvm) populates it via
            // class_getInstanceVariable after the class is registered;
            // IMP trampolines read it to find the __sx_state ivar.
            self.declareObjcDefinedStateIvarGlobal(fcd.name);
            // Per-class class-object global. -dealloc reads
            // it to build an `objc_super` struct for `[super dealloc]`
            // dispatch via `objc_msgSendSuper2`.
            self.declareObjcDefinedClassGlobal(fcd.name);
        }
        self.registerObjcDefinedClassMethods(fcd);
    }
}

/// The runtime-class registry is name-keyed program-wide, so two
/// modules declaring the same sx name would race the slot silently (last-wins),
/// resolving the loser's member calls against the winner's surface. Extern
/// declarations are C-header-like per-module VIEWS of one runtime class, so
/// same-name externs binding the SAME runtime class MERGE into a union surface
/// (every consumer sees the union through the
/// map). Genuine conflicts diagnose: different runtime bindings, any
/// sx-defined (export) duplicate, same-name methods with different
/// static-ness/arity/selector, or an `extends =` that closes a cycle.
fn upsertRuntimeClass(self: *Lowering, key: []const u8, fcd: *const ast.RuntimeClassDecl) void {
    const existing = self.program_index.lookup(.runtime_class, key) orelse {
        if (extendsClosesCycle(self, key, fcd.members, fcd.extends_span)) return;
        self.program_index.put(.runtime_class, self.declId(.{ .runtime_class_decl = fcd }, fcd.source_file), key, fcd);
        return;
    };
    if (existing == fcd) return;
    const src_a = existing.source_file orelse "<unknown>";
    const src_b = fcd.source_file orelse (self.current_source_file orelse "<unknown>");
    if (!existing.is_extern or !fcd.is_extern) {
        if (self.diagnostics) |d| {
            d.addFmt(.err, null, "duplicate runtime-class declaration '{s}': an sx-defined (export) class allows exactly one declaration — declared in {s} and {s}", .{ key, src_a, src_b });
        }
        return;
    }
    if (existing.runtime != fcd.runtime or !std.mem.eql(u8, existing.runtime_path, fcd.runtime_path)) {
        if (self.diagnostics) |d| {
            d.addFmt(.err, null, "extern runtime-class name '{s}' binds different runtime classes: \"{s}\" (in {s}) vs \"{s}\" (in {s}) — one sx name, one runtime class", .{ key, existing.runtime_path, src_a, fcd.runtime_path, src_b });
        }
        return;
    }

    var members = std.ArrayList(ast.RuntimeClassMember).empty;
    members.appendSlice(self.alloc, existing.members) catch return;
    for (fcd.members) |m| {
        switch (m) {
            .method => |md| {
                var conflict = false;
                var present = false;
                for (existing.members) |em| {
                    if (em != .method) continue;
                    const emd = em.method;
                    if (!std.mem.eql(u8, emd.name, md.name)) continue;
                    const same_sel = (emd.selector_override == null and md.selector_override == null) or
                        (emd.selector_override != null and md.selector_override != null and
                            std.mem.eql(u8, emd.selector_override.?, md.selector_override.?));
                    // Arity + selector identify the dispatch; static-ness is
                    // NOT compared — it derives from the `*Self` spelling, so
                    // `self: *Self` vs `self: *NSObject` (both instance) would
                    // false-conflict, while a true static/instance pair
                    // already differs in params.len (statics carry no self).
                    if (emd.params.len == md.params.len and same_sel) {
                        present = true;
                    } else {
                        conflict = true;
                    }
                    break;
                }
                if (conflict) {
                    if (self.diagnostics) |d| {
                        d.addFmt(.err, null, "extern runtime-class '{s}': method '{s}' declared with conflicting shapes in {s} and {s} (static-ness, arity, or @ObjcMethod differ)", .{ key, md.name, src_a, src_b });
                    }
                    return;
                }
                if (!present) members.append(self.alloc, m) catch return;
            },
            .field => |fd| {
                var dup = false;
                for (existing.members) |em| {
                    if (em == .field and std.mem.eql(u8, em.field.name, fd.name)) {
                        dup = true;
                        break;
                    }
                }
                if (dup) {
                    if (self.diagnostics) |d| {
                        d.addFmt(.err, null, "extern runtime-class '{s}': field '{s}' declared in both {s} and {s} — declare it in one view", .{ key, fd.name, src_a, src_b });
                    }
                    return;
                }
                members.append(self.alloc, m) catch return;
            },
            .extends => |parent| {
                var existing_parent: ?[]const u8 = null;
                for (existing.members) |em| {
                    if (em == .extends) {
                        existing_parent = em.extends;
                        break;
                    }
                }
                if (existing_parent) |ep| {
                    if (!std.mem.eql(u8, ep, parent)) {
                        if (self.diagnostics) |d| {
                            d.addFmt(.err, null, "extern runtime-class '{s}': extends = disagrees — '{s}' (in {s}) vs '{s}' (in {s})", .{ key, ep, src_a, parent, src_b });
                        }
                        return;
                    }
                } else {
                    members.append(self.alloc, m) catch return;
                }
            },
            .implements => |proto| {
                var dup = false;
                for (existing.members) |em| {
                    if (em == .implements and std.mem.eql(u8, em.implements, proto)) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) members.append(self.alloc, m) catch return;
            },
        }
    }

    // Nothing new (a re-scan of an already-merged pair) — keep the
    // existing entry, no fresh allocation.
    if (members.items.len == existing.members.len) return;

    const merged = self.alloc.create(ast.RuntimeClassDecl) catch return;
    merged.* = existing.*;
    merged.members = self.alloc.dupe(ast.RuntimeClassMember, members.items) catch return;
    if (extendsClosesCycle(self, key, merged.members, fcd.extends_span)) return;
    const id = self.program_index.nameIndex(.runtime_class).get(key) orelse return;
    self.program_index.set(.runtime_class, id, merged);
}

/// The registered `extends =` graph is a forest, so a walk from `members`'
/// parent alias ends at an unregistered name or at `key` itself. Reaching
/// `key` diagnoses the cycle at `span` and keeps the entry out of the map.
fn extendsClosesCycle(self: *Lowering, key: []const u8, members: []const ast.RuntimeClassMember, span: ast.Span) bool {
    var walk = extendsAlias(members) orelse return false;
    var chain = std.ArrayList(u8).empty;
    chain.appendSlice(self.alloc, key) catch return false;
    while (true) {
        chain.appendSlice(self.alloc, " extends ") catch return false;
        chain.appendSlice(self.alloc, walk) catch return false;
        if (std.mem.eql(u8, walk, key)) break;
        const parent = self.program_index.lookup(.runtime_class, walk) orelse return false;
        walk = extendsAlias(parent.members) orelse return false;
    }
    if (self.diagnostics) |d| {
        d.addFmt(.err, span, "cyclic `extends =` chain: {s}", .{chain.items});
    }
    return true;
}

pub fn extendsAlias(members: []const ast.RuntimeClassMember) ?[]const u8 {
    for (members) |m| switch (m) {
        .extends => |alias| return alias,
        else => {},
    };
    return null;
}

/// Resolve the `extends = ParentAlias` declaration on a sx-defined
/// `@ObjcClass` to the actual Obj-C runtime class name. Falls
/// back to "NSObject" when no `extends =` is declared.
/// Aliases that resolve to runtime Obj-C classes use the
/// runtime_path; aliases for OTHER sx-defined classes use the
/// alias name directly (which equals the Obj-C class name for
/// sx-defined classes).
pub fn resolveObjcParentName(self: *Lowering, fcd: *const ast.RuntimeClassDecl) []const u8 {
    for (fcd.members) |m| switch (m) {
        .extends => |alias| {
            if (self.program_index.lookup(.runtime_class, alias)) |parent_fcd| {
                if (parent_fcd.is_extern) return parent_fcd.runtime_path;
                // Sx-defined parent — its alias IS its Obj-C name.
                return parent_fcd.name;
            }
            // Unknown alias — pass through as-is and let the
            // runtime diagnose if it's genuinely wrong.
            return alias;
        },
        else => {},
    };
    return "NSObject";
}

/// Declare a per-class global `__<ClassName>_state_ivar : *void = null`.
/// emit_llvm's `emitObjcDefinedClassInit` constructor fills it in via
/// `class_getInstanceVariable(cls, "__sx_state")` once per module load.
pub fn declareObjcDefinedStateIvarGlobal(self: *Lowering, class_name: []const u8) void {
    const gname = std.fmt.allocPrint(self.alloc, "__{s}_state_ivar", .{class_name}) catch return;
    const name_id = self.module.types.internString(gname);
    _ = self.module.addGlobal(.{
        .name = name_id,
        .ty = self.module.types.ptrTo(.void),
        .init_val = .null_val,
        .is_extern = false,
        .is_const = false,
    });
}

/// Declare a per-class global `__<ClassName>_class : *void = null`.
/// emit_llvm's `emitObjcDefinedClassInit` constructor stores the
/// freshly-allocated Class pointer into it after objc_registerClassPair.
/// The synthesized `-dealloc` IMP reads it to construct an `objc_super`
/// for `[super dealloc]` dispatch.
pub fn declareObjcDefinedClassGlobal(self: *Lowering, class_name: []const u8) void {
    const gname = std.fmt.allocPrint(self.alloc, "__{s}_class", .{class_name}) catch return;
    const name_id = self.module.types.internString(gname);
    _ = self.module.addGlobal(.{
        .name = name_id,
        .ty = self.module.types.ptrTo(.void),
        .init_val = .null_val,
        .is_extern = false,
        .is_const = false,
    });
}

/// For each bodied instance method on an sx-defined `@ObjcClass`,
/// synthesize an `FnDecl` from the `RuntimeMethodDecl`, register it
/// in `fn_ast_map` under `<ClassName>.<methodName>`, declare the IR
/// function, AND collect per-method registration data (selector
/// mangling + type encoding + IMP symbol name) into the class's
/// cache entry so emit_llvm can wire up `class_addMethod` calls
/// Bodyless declarations are skipped — they
/// reference inherited / external methods, not sx-side bodies.
pub fn registerObjcDefinedClassMethods(self: *Lowering, fcd: *const ast.RuntimeClassDecl) void {
    // Set current_runtime_class so `*Self` substitutions in
    // declareFunction's type resolution find the state struct.
    const saved = self.current_runtime_class;
    self.current_runtime_class = fcd;
    defer self.current_runtime_class = saved;

    var method_infos = std.ArrayList(Module.ObjcDefinedMethodEntry).empty;

    for (fcd.members) |m| {
        const method = switch (m) {
            .method => |md| md,
            else => continue,
        };
        const body = method.body orelse continue;
        const fd = self.synthesizeFnDeclFromObjcMethod(method, body) orelse continue;
        const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ fcd.name, method.name }) catch continue;
        self.program_index.registerFunction(qualified, fd, self.functionEnvironment(fd));
        self.declareFunction(fd, qualified);

        // Selector mangling — A.1's deriveObjcSelector handles
        // `@ObjcMethod("...")` override + the default rule. Static
        // methods use the same mangling rule (their first param
        // ISN'T *Self, so no offset).
        //
        // ABI for the IMP signature (both instance + class methods):
        //   `(recv: id|Class, _cmd: SEL, ...user_args) -> ret`
        // For instance methods the user-declared self is at param[0]
        // (skipped); class methods have no self in the AST.
        const user_param_start: usize = if (method.is_static) 0 else 1;
        const user_arg_count = if (method.params.len > user_param_start) method.params.len - user_param_start else 0;
        const sel_info = self.objc().deriveObjcSelector(method, user_arg_count);

        const ret_ty: TypeId = if (method.return_type) |rt| self.resolveType(rt) else .void;
        var arg_tys = std.ArrayList(TypeId).empty;
        defer arg_tys.deinit(self.alloc);
        if (method.params.len > user_param_start) {
            for (method.params[user_param_start..]) |p_node| {
                arg_tys.append(self.alloc, self.resolveType(p_node)) catch unreachable;
            }
        }
        const encoding = self.objc().objcTypeEncodingFromSignature(ret_ty, arg_tys.items, null) catch continue;

        const imp_name = std.fmt.allocPrint(self.alloc, "__{s}_{s}_imp", .{ fcd.name, method.name }) catch continue;

        method_infos.append(self.alloc, .{
            .sel = sel_info.sel,
            .encoding = encoding,
            .imp_name = imp_name,
            .is_class = method.is_static,
        }) catch unreachable;
    }

    if (method_infos.items.len > 0) {
        const methods_slice = method_infos.toOwnedSlice(self.alloc) catch return;
        self.module.setObjcDefinedClassMethods(fcd.name, methods_slice);
    }
}

/// Build an `FnDecl` whose params are zipped from the
/// `RuntimeMethodDecl.params` (type nodes) and `param_names`. Used
/// to feed sx-defined class methods through the standard
/// fn-lowering pipeline. Allocator-owned; lives for the duration
/// of the Lowering pass.
pub fn synthesizeFnDeclFromObjcMethod(self: *Lowering, method: ast.RuntimeMethodDecl, body: *ast.Node) ?*ast.FnDecl {
    if (method.params.len != method.param_names.len) return null;
    var params = std.ArrayList(ast.Param).empty;
    for (method.params, method.param_names) |type_node, p_name| {
        params.append(self.alloc, .{
            .name = p_name,
            .name_span = .{ .start = 0, .end = 0 },
            .type_expr = type_node,
        }) catch unreachable;
    }
    const fd = self.alloc.create(ast.FnDecl) catch return null;
    fd.* = .{
        .name = method.name,
        .params = params.toOwnedSlice(self.alloc) catch unreachable,
        .return_type = method.return_type,
        .body = body,
    };
    return fd;
}

/// If `name` matches an sx-defined `@ObjcClass`'s qualified-method
/// pattern (`<ClassName>.<methodName>`), return the class's
/// RuntimeClassDecl. Used by `lowerFunction` to set
/// `current_runtime_class` so `*Self` resolves to the state struct
/// during body lowering.
pub fn lookupObjcDefinedClassForMethod(self: *Lowering, name: []const u8) ?*const ast.RuntimeClassDecl {
    const dot = std.mem.indexOf(u8, name, ".") orelse return null;
    return self.module.lookupObjcDefinedClass(name[0..dot]);
}

/// Lazily declare the `sx_jni_env_tl_get` / `sx_jni_env_tl_set`
/// runtime externs. The storage lives in
/// `library/vendors/sx_jni_runtime/sx_jni_env_tl.c` as a
/// `_Thread_local` slot — keeping it OUT of the user's IR module
/// is what lets the LLVM ORC JIT load the module cleanly without
/// orc_rt platform support. AOT targets get the same .c file
/// linked in via `needs_jni_env_tl_runtime`, which Compilation
/// reads to append a synthetic c_import alongside the user's.
pub fn getJniEnvTlFids(self: *Lowering) struct { get: FuncId, set: FuncId } {
    self.needs_jni_env_tl_runtime = true;
    const ptr_ty = self.module.types.ptrTo(.void);
    if (self.jni_env_tl_get_fid == null) {
        const name = self.module.types.internString("sx_jni_env_tl_get");
        const fid = self.builder.declareExtern(name, &.{}, ptr_ty);
        const func = self.module.getFunctionMut(fid);
        func.call_conv = .c;
        self.jni_env_tl_get_fid = fid;
    }
    if (self.jni_env_tl_set_fid == null) {
        const name = self.module.types.internString("sx_jni_env_tl_set");
        const env_param = self.module.types.internString("env");
        var params = std.ArrayList(inst_mod.Function.Param).empty;
        params.append(self.alloc, .{ .name = env_param, .ty = ptr_ty }) catch unreachable;
        const fid = self.builder.declareExtern(name, params.toOwnedSlice(self.alloc) catch unreachable, .void);
        const func = self.module.getFunctionMut(fid);
        func.call_conv = .c;
        self.jni_env_tl_set_fid = fid;
    }
    return .{ .get = self.jni_env_tl_get_fid.?, .set = self.jni_env_tl_set_fid.? };
}

/// When a namespaced import (`Ns :: @import "..."`) contains runtime-class
/// declarations, ALSO register them under their qualified name `Ns.Class`
/// so receiver types like `*Ns.Class` can find the fcd. The recursive
/// scan/lower already handles bare-name registration; this only adds the
/// qualified-name entry, so cross-class refs in method signatures
/// (`*View` → bare lookup) still work.
pub fn registerNamespacedRuntimeClasses(self: *Lowering, ns: *const ast.NamespaceDecl) void {
    const gop = self.runtime_class_namespaces.getOrPut(ns) catch @panic("out of memory");
    if (gop.found_existing) return;
    for (ns.decls) |inner| {
        if (inner.data == .runtime_class_decl) {
            const fcd = &inner.data.runtime_class_decl;
            const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ ns.name, fcd.name }) catch fcd.name;
            upsertRuntimeClass(self, qualified, fcd);
        } else if (inner.data == .namespace_decl) {
            // Nested namespaces — qualify with both prefixes.
            self.registerNamespacedRuntimeClasses(&inner.data.namespace_decl);
        }
    }
}

// ── JNI class stubs ────────────────────────────────────────────

pub fn synthesizeJniClassStubs(self: *Lowering) void {
    var seen = std.StringHashMap(void).init(self.alloc);
    defer seen.deinit();

    var it = self.program_index.iterator(.runtime_class);
    while (it.next()) |entry| {
        const fcd = entry.value;
        if (fcd.is_extern) continue;
        if (fcd.runtime != .jni_class) continue;
        if (seen.contains(fcd.runtime_path)) continue;
        seen.put(fcd.runtime_path, {}) catch continue;

        for (fcd.members) |m| switch (m) {
            .method => |md| {
                if (md.body == null) continue;
                if (md.is_static) continue; // future: emit static native ABI without `self`
                if (!javaSignatureHolds(self, entry.id, fcd, md)) continue;
                self.synthesizeJniClassStub(fcd, md);
            },
            else => {},
        };
    }
}

/// Whether the `@JniMethod(descriptor = ...)` of the method `md`, where it
/// gives one, names the Java type that each parameter and the result of the
/// method pass as, which the Java class takes its types from. One that does
/// not is an error at the method's first parameter.
fn javaSignatureHolds(self: *Lowering, id: imports.DeclId, fcd: *const ast.RuntimeClassDecl, md: ast.RuntimeMethodDecl) bool {
    const desc = md.jni_descriptor_override orelse return true;
    const sig = jni_java_emit.descriptorSignature(self.alloc, md) catch |err| {
        if (err == error.OutOfMemory) @panic("out of memory");
        if (self.diagnostics) |d| {
            const source = if (self.program_index.decl_table) |table| table.get(id).source else null;
            const span: ?ast.Span = if (md.param_name_spans.len > 0) md.param_name_spans[0] else null;
            const start: usize = if (md.is_static) 0 else 1;
            const count = md.params.len -| start;
            d.addFmtInFile(.err, source, span, "the JNI descriptor \"{s}\" of '{s}.{s}' does not name the Java types of its {d} {s} and of its return type", .{ desc, fcd.name, md.name, count, if (count == 1) "parameter" else "parameters" });
        }
        return false;
    };
    if (sig) |s| s.deinit(self.alloc);
    return true;
}

pub fn synthesizeJniClassStub(self: *Lowering, fcd: *const ast.RuntimeClassDecl, md: ast.RuntimeMethodDecl) void {
    // Flow narrowing is per-function: each native-method stub body
    // gets its own `Ref` space (reset by `beginFunction` below) that OVERLAPS
    // both the enclosing pass and a sibling method's stub. Without isolation the
    // previous method's `narrowed_refs` indices falsely match this body's `Ref`s
    // and permit an unsound unwrap of a non-present optional. Clear on entry,
    // restore on exit — same contract as the closure / monomorphization paths.
    var nested_guard = Lowering.NestedBodyGuard.enter(self);
    defer nested_guard.restore();

    const mangled = jni_descriptor.jniMangleNativeName(self.alloc, fcd.runtime_path, md.name) catch return;
    const name_id = self.module.types.internString(mangled);

    const ptr_void = self.module.types.ptrTo(.void);
    var params = std.ArrayList(inst_mod.Function.Param).empty;
    params.append(self.alloc, .{
        .name = self.module.types.internString("env"),
        .ty = ptr_void,
    }) catch return;
    params.append(self.alloc, .{
        .name = self.module.types.internString("self"),
        .ty = ptr_void,
    }) catch return;

    // User's declared params (skip the implicit `*Self` at index 0 for
    // instance methods — we synthesized `self` above as the jobject).
    const param_start: usize = 1;
    for (md.params[param_start..], 0..) |p_node, i| {
        const pty = jniMapParamType(self, p_node);
        params.append(self.alloc, .{
            .name = self.module.types.internString(md.param_names[param_start + i]),
            .ty = pty,
        }) catch return;
    }

    const ret_ty = if (md.return_type) |rt| jniMapParamType(self, rt) else .void;
    // Java has no error channel to receive: a native method declared failable
    // has nowhere to put its tag, so the declaration itself is refused rather
    // than lowered into a stub that encodes the set as an integer.
    if (self.errorChannelOf(ret_ty)) |_| {
        if (self.diagnostics) |d| {
            const span = if (md.return_type) |rt| rt.span else md.body.?.span;
            d.addFmt(.err, span, "native JNI method '{s}.{s}' is failable — a Java method has no error channel to carry its result; return the value and signal failure in-band instead", .{ fcd.name, md.name });
        }
        return;
    }
    const params_slice = params.toOwnedSlice(self.alloc) catch return;

    _ = self.builder.beginFunction(name_id, params_slice, ret_ty);
    self.builder.currentFunc().linkage = .external;
    self.builder.currentFunc().call_conv = .c;

    const entry_name = self.module.types.internString("entry");
    const entry = self.builder.appendBlock(entry_name, &.{});
    self.builder.switchToBlock(entry);

    var scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
    defer scope.deinit();
    const saved_scope = self.scope;
    self.scope = &scope;
    defer self.scope = saved_scope;

    for (params_slice, 0..) |p, i| {
        const slot = self.builder.alloca(p.ty);
        const param_ref = Ref.fromIndex(@intCast(i));
        self.builder.store(slot, param_ref);
        scope.put(self.module.types.getString(p.name), .{ .ref = slot, .ty = p.ty, .is_alloca = true });
    }

    // Bind the JNIEnv* so the method body and its callees see it:
    // the lexical stack (same function) and `context.jni` (callees).
    // The JNI runtime guarantees the env passed to a native method is
    // valid for the calling thread.
    const env_slot = scope.lookup("env").?.ref;
    const env_loaded = self.builder.load(env_slot, ptr_void);
    const env_stack_base = self.jni_env_stack_base;
    self.jni_env_stack_base = self.jni_env_stack.items.len;
    self.jni_env_stack.append(self.alloc, env_loaded) catch {};
    defer {
        _ = self.jni_env_stack.pop();
        self.jni_env_stack_base = env_stack_base;
    }

    // Record method context so `super.method(args)` inside the body
    // can find the parent class (via `extends =`) and the method's
    // signature.
    const saved_fcd = self.current_runtime_class;
    const saved_method = self.current_runtime_method;
    self.current_runtime_class = fcd;
    self.current_runtime_method = md;
    defer {
        self.current_runtime_class = saved_fcd;
        self.current_runtime_method = saved_method;
    }

    // The JVM calls a native method with no sx context: the body runs on a
    // stack copy of the constant default Context, its `jni` this call's env.
    const saved_ctx_ref_jni = self.current_ctx_ref;
    defer self.current_ctx_ref = saved_ctx_ref_jni;
    if (self.implicit_ctx_enabled) {
        if (self.program_index.lookup(.global, "kDefaultContext")) |dctx_gi| {
            if (self.module.types.findByName(self.module.types.internString("Context"))) |ctx_ty| {
                const default_ctx = self.builder.emit(.{ .global_addr = dctx_gi.id }, ptr_void);
                const ctx_slot = self.builder.alloca(ctx_ty);
                self.builder.store(ctx_slot, self.builder.load(default_ctx, ctx_ty));
                if (self.fieldLvaluePtr(ctx_slot, ctx_ty, "jni")) |fl| {
                    self.builder.store(fl.ptr, env_loaded);
                }
                self.current_ctx_ref = ctx_slot;
            }
        }
    }

    // A stub is its own function boundary: an enclosing named-return function's
    // slots are not this body's to synthesize.
    const saved_nrn_jni = self.named_return_names;
    const saved_nrd_jni = self.named_return_defaults;
    self.named_return_names = null;
    self.named_return_defaults = null;
    defer {
        self.named_return_names = saved_nrn_jni;
        self.named_return_defaults = saved_nrd_jni;
    }
    self.lowerFunctionBody(md.body.?, ret_ty, false);

    self.builder.finalize();
}

/// JNI param/return type resolution: user-declared types pass through
/// `resolveType` so the method body can dispatch on richer runtime-class
/// types (`holder.getSurface()` etc.). At LLVM level both `*SurfaceHolder`
/// and `*void` lower to the same `ptr`, so the C ABI shape Java sees is
/// unchanged — only sx-side method resolution benefits.
fn jniMapParamType(self: *Lowering, type_node: *ast.Node) TypeId {
    return self.resolveType(type_node);
}
