//! `@intrinsic` declarations and calls, `@cpu.enable` functions, `@cpu.has`
//! and the proof that a call or a reference has the CPU features its callee
//! needs: `baseline ∪ the caller's @cpu.enable ∪ the @cpu.has conditions that
//! hold where it is`.
const std = @import("std");
const ast = @import("../../ast.zig");
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const mod_mod = @import("../module.zig");
const imports = @import("../../imports.zig");
const cpu_features = @import("../../cpu_features.zig");
const llvm = @import("../../llvm_api.zig");
const lower = @import("../lower.zig");

const Lowering = lower.Lowering;
const Node = ast.Node;
const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;
const CpuSet = mod_mod.CpuSet;

/// The directory, under a library root, whose files may declare `@intrinsic`.
const arch_dir = "modules/std/arch";

/// True when `file` sits directly in `modules/std/arch` of a library root
/// that the compiler searched.
pub fn isStdArchFile(self: *Lowering, file: ?[]const u8) bool {
    const f = file orelse return false;
    const dir = std.fs.path.dirname(f) orelse return false;
    for (self.stdlib_paths) |root| {
        const candidate = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ root, arch_dir }) catch continue;
        if (imports.sameFileIdentity(self.alloc, dir, candidate)) return true;
    }
    return false;
}

fn featureList(set: []const u16, alloc: std.mem.Allocator) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (set, 0..) |index, i| {
        if (i > 0) out.appendSlice(alloc, ", ") catch {};
        const f = cpu_features.features[index];
        out.print(alloc, ".{s}.{s}", .{ @tagName(f.arch), f.sx_name }) catch {};
    }
    return out.items;
}

/// Copies the CPU attributes of `fd` to its IR function: the `@cpu.require`
/// of an `@intrinsic`, or the `@cpu.enable` of a body. A body under
/// construction proves its own `@cpu.enable`.
pub fn applyFnDeclAttrs(self: *Lowering, fd: *const ast.FnDecl, fid: FuncId) void {
    const set = fd.cpu_enable orelse fd.cpu_require orelse return;
    const func = self.module.getFunctionMut(fid);
    func.cpu_features = set.features;
    if (self.builder.cursor.func == fid) self.builder.cursor.cpu_proven.setUnion(mod_mod.cpuSetOf(set.features));
}

/// Refuses `@cpu.enable` where the function's entry is not an SX call that
/// lowering proves, and features that the target cannot enable per function.
pub fn validateCpuEnable(self: *Lowering, fd: *const ast.FnDecl, name: []const u8) void {
    const set = fd.cpu_enable orelse return;
    const d = self.diagnostics orelse return;
    const why: ?[]const u8 = if (std.mem.eql(u8, name, "main") or std.mem.eql(u8, name, "JNI_OnLoad") or std.mem.startsWith(u8, name, "Java_"))
        "an entry point that the OS calls"
    else if (fd.extern_export != .none)
        "an 'extern' or 'export' function"
    else if (fd.is_get or fd.is_set)
        "a '@get' or '@set' accessor"
    else if (lower.Lowering.hasComptimeParams(fd))
        "a function with a compile-time value parameter"
    else
        null;
    if (why) |reason| {
        d.addFmt(.err, set.span, "'@cpu.enable' is not allowed on {s}: its callers cannot prove the features", .{reason});
        return;
    }
    const tc = self.target_config orelse return;
    if (tc.isWasm()) for (set.features) |index| {
        const f = cpu_features.features[index];
        if (f.arch == .wasm and !(tc.baselineHasFeature(f.llvm_name.ptr) orelse false))
            d.addFmt(.err, set.span, "WebAssembly cannot enable '.wasm.{s}' in one function: build with '--features +{s}'", .{ f.sx_name, f.llvm_name });
    };
}

/// The type descriptor of `ty` for `sx_llvm_check_intrinsic`, or null for a
/// type that an `@intrinsic` cannot take.
fn descriptor(self: *Lowering, ty: TypeId) ?[]const u8 {
    if (ty == .void) return "void";
    if (ty == .f32) return "f32";
    if (ty == .f64) return "f64";
    if (self.module.types.integerLayout(ty)) |layout| return std.fmt.allocPrint(self.alloc, "i{d}", .{layout.width}) catch null;
    if (ty.isBuiltin()) return null;
    switch (self.module.types.get(ty)) {
        .pointer => return "ptr",
        .vector => |v| {
            if (v.element == .bool) return null;
            const elem = descriptor(self, v.element) orelse return null;
            return std.fmt.allocPrint(self.alloc, "v{d}{s}", .{ v.length, elem }) catch null;
        },
        else => return null,
    }
}

/// Declares an `@intrinsic("llvm.…")` function: an IR function with no body
/// and no implicit context, which a call reaches as the LLVM intrinsic.
pub fn declareLlvmIntrinsic(self: *Lowering, fd: *const ast.FnDecl, name: []const u8) void {
    const intrinsic_name = fd.llvm_intrinsic.?;
    const span = fd.llvm_intrinsic_span;
    const d = self.diagnostics;
    if (!isStdArchFile(self, self.current_source_file)) {
        if (d) |diags| diags.addFmt(.err, span, "'@intrinsic' is declared only in modules/std/arch; import the declaration from there", .{});
        return;
    }
    const ret_ty = self.resolveReturnType(fd);
    var params = std.ArrayList(Function.Param).empty;
    var descriptors = std.ArrayList([*:0]const u8).empty;
    var ok = true;
    for (fd.params) |*p| {
        const pty = self.resolveParamType(p);
        params.append(self.alloc, .{ .name = self.module.types.internString(p.name), .ty = pty }) catch unreachable;
        const desc = descriptor(self, pty) orelse {
            if (d) |diags| diags.addFmt(.err, p.type_expr.span, "an '@intrinsic' parameter is an integer, a float, a pointer or a '@Vector' of integers or floats", .{});
            ok = false;
            continue;
        };
        descriptors.append(self.alloc, (self.alloc.dupeZ(u8, desc) catch unreachable).ptr) catch unreachable;
    }
    const ret_desc = descriptor(self, ret_ty) orelse blk: {
        if (d) |diags| diags.addFmt(.err, if (fd.return_type) |rt| rt.span else span, "an '@intrinsic' returns nothing, an integer, a float, a pointer or a '@Vector' of integers or floats", .{});
        ok = false;
        break :blk "void";
    };
    if (!ok) return;

    var imm_mask: c_ulonglong = 0;
    const name_z = self.alloc.dupeZ(u8, intrinsic_name) catch unreachable;
    const ret_z = self.alloc.dupeZ(u8, ret_desc) catch unreachable;
    if (llvm.c.sx_llvm_check_intrinsic(name_z.ptr, ret_z.ptr, @ptrCast(descriptors.items.ptr), @intCast(descriptors.items.len), &imm_mask)) |msg| {
        defer std.c.free(msg);
        if (d) |diags| diags.addFmt(.err, span, "{s}", .{std.mem.span(msg)});
        return;
    }
    for (fd.params, 0..) |p, i| {
        const imm = i < 64 and (imm_mask >> @intCast(i)) & 1 == 1;
        if (imm and !p.is_comptime) {
            if (d) |diags| diags.addFmt(.err, p.name_span, "'{s}' takes an immediate here: write the parameter '${s}'", .{ intrinsic_name, p.name });
            ok = false;
        } else if (!imm and p.is_comptime) {
            if (d) |diags| diags.addFmt(.err, p.name_span, "'{s}' takes no immediate here: write the parameter '{s}'", .{ intrinsic_name, p.name });
            ok = false;
        }
    }
    if (!ok) return;
    validateRequiredArch(self, fd);

    const fid = self.builder.declareExtern(self.module.types.internString(name), params.items, ret_ty);
    const func = self.module.getFunctionMut(fid);
    func.linkage = .internal;
    func.call_conv = .default;
    func.has_implicit_ctx = false;
    func.source_file = self.current_source_file;
    func.llvm_intrinsic = self.module.types.internString(intrinsic_name);
    applyFnDeclAttrs(self, fd, fid);
    self.bindDeclFuncId(fd, fid);
}

/// The `@cpu.require` of an `@intrinsic` names the architecture of the
/// intrinsic's target prefix (`llvm.x86.`, `llvm.aarch64.`, `llvm.wasm.`).
fn validateRequiredArch(self: *Lowering, fd: *const ast.FnDecl) void {
    const set = fd.cpu_require orelse return;
    const name = fd.llvm_intrinsic.?;
    const arch = cpu_features.features[set.features[0]].arch;
    const prefix: []const u8 = switch (arch) {
        .x86 => "llvm.x86.",
        .aarch64 => "llvm.aarch64.",
        .wasm => "llvm.wasm.",
    };
    if (!std.mem.startsWith(u8, name, prefix)) {
        if (self.diagnostics) |d| d.addFmt(.err, set.span, "'{s}' is no intrinsic of '{s}'", .{ name, @tagName(arch) });
    }
}

/// The architecture of an `@intrinsic` name's target prefix, or null for a
/// target-independent intrinsic.
fn intrinsicArch(name: []const u8) ?cpu_features.Arch {
    if (std.mem.startsWith(u8, name, "llvm.x86.")) return .x86;
    if (std.mem.startsWith(u8, name, "llvm.aarch64.")) return .aarch64;
    if (std.mem.startsWith(u8, name, "llvm.wasm.")) return .wasm;
    return null;
}

/// Refuses a call of an `@intrinsic` of another architecture than the
/// target's, at the call. The declaration itself stays importable.
pub fn refuseForeignIntrinsic(self: *Lowering, fd: *const ast.FnDecl, span: ast.Span) bool {
    const arch = intrinsicArch(fd.llvm_intrinsic orelse return false) orelse return false;
    const tc = self.target_config orelse return false;
    const target = targetArch(tc) orelse return false;
    if (arch == target) return false;
    if (self.diagnostics) |d| d.addFmt(.err, span, "'{s}' is an intrinsic of '{s}', and the target is not", .{ fd.llvm_intrinsic.?, @tagName(arch) });
    return true;
}

/// The architecture of `cpu_features` that the target is, or null for a
/// target of none of them.
pub fn targetArch(tc: anytype) ?cpu_features.Arch {
    if (tc.isX86_64()) return .x86;
    if (tc.isAarch64()) return .aarch64;
    if (tc.isWasm()) return .wasm;
    return null;
}

/// A call of an `@intrinsic` that takes an immediate: the immediates fold to
/// constants of their parameter types, and the call is
/// `.call_llvm_intrinsic`.
pub fn lowerLlvmIntrinsicCall(self: *Lowering, fd: *const ast.FnDecl, call_node: *const ast.Call) Ref {
    const span = call_node.callee.span;
    if (self.declFuncId(fd) == null) {
        const saved = self.lexicalContext();
        defer self.restoreLexicalContext(saved);
        self.setFunctionContext(fd);
        self.declareFunction(fd, fd.name);
    }
    const fid = self.declFuncId(fd) orelse return self.poison(.unresolved);
    if (refuseForeignIntrinsic(self, fd, span)) return self.poison(.unresolved);
    const func = self.module.getFunction(fid);
    if (call_node.args.len != fd.params.len) {
        if (self.diagnostics) |d| d.addFmt(.err, span, "'{s}' takes {d} arguments, and the call gives {d}", .{ fd.name, fd.params.len, call_node.args.len });
        return self.poison(.unresolved);
    }
    const args = self.alloc.alloc(Ref, fd.params.len) catch unreachable;
    for (fd.params, call_node.args, func.params, args) |p, arg, param, *out| {
        if (p.is_comptime) {
            const value = self.evalComptimeInt(arg) orelse {
                if (self.diagnostics) |d| d.addFmt(.err, arg.span, "'${s}' takes a compile-time integer", .{p.name});
                return self.poison(.unresolved);
            };
            const layout = self.module.types.integerLayout(param.ty).?;
            const fits = if (layout.signed)
                value >= -(@as(i128, 1) << @intCast(layout.width - 1)) and value < (@as(i128, 1) << @intCast(layout.width - 1))
            else
                value >= 0 and value < (@as(i128, 1) << @intCast(layout.width));
            if (!fits) {
                if (self.diagnostics) |d| d.addFmt(.err, arg.span, "{d} does not fit the immediate '${s}: {s}'", .{ value, p.name, self.formatTypeName(param.ty) });
                return self.poison(.unresolved);
            }
            out.* = self.builder.constInt(value, param.ty);
        } else {
            var dem = self.enterDemand(.{ .coerce = param.ty });
            defer dem.restore();
            const value = self.lowerExpr(arg);
            out.* = self.coerceToType(value, self.builder.getRefType(value), param.ty);
        }
    }
    if (!self.builder.cpuProven(func.cpu_features)) self.builder.cpu_unproven.append(self.module.alloc, .{
        .func = self.builder.cursor.func.?,
        .callee = fid,
        .span = .{ .start = span.start, .end = span.end },
    }) catch unreachable;
    return self.builder.emit(.{ .call_llvm_intrinsic = .{ .name = func.llvm_intrinsic.?, .args = args, .requires = func.cpu_features } }, func.ret);
}

/// `@cpu.has(…)`: a `.cpu_has` of the set. A feature that a process cannot
/// probe (privileged, or no ISA feature) is an error.
pub fn lowerCpuHas(self: *Lowering, set: ast.CpuFeatureSet) Ref {
    for (set.features) |index| {
        const f = cpu_features.features[index];
        if (!f.userspace) {
            if (self.diagnostics) |d| d.addFmt(.err, set.span, "'.{s}.{s}' is not a feature that a process can probe", .{ @tagName(f.arch), f.sx_name });
            return self.poison(.bool);
        }
    }
    return self.builder.emit(.{ .cpu_has = .{ .features = set.features } }, .bool);
}

/// The CPU features that hold when `cond` is `polarity`: `@cpu.has`, `!`,
/// `and`, `or`, `== true` and `== false`.
pub fn cpuNarrowedBy(cond: *const Node, polarity: bool) CpuSet {
    switch (cond.data) {
        .cpu_has => |set| return if (polarity) mod_mod.cpuSetOf(set.features) else CpuSet.initEmpty(),
        .unary_op => |u| return if (u.op == .not) cpuNarrowedBy(u.operand, !polarity) else CpuSet.initEmpty(),
        .binary_op => |b| switch (b.op) {
            .and_op => {
                var l = cpuNarrowedBy(b.lhs, polarity);
                const r = cpuNarrowedBy(b.rhs, polarity);
                if (polarity) l.setUnion(r) else l.setIntersection(r);
                return l;
            },
            .or_op => {
                var l = cpuNarrowedBy(b.lhs, polarity);
                const r = cpuNarrowedBy(b.rhs, polarity);
                if (polarity) l.setIntersection(r) else l.setUnion(r);
                return l;
            },
            .eq, .neq => {
                const lit = if (b.rhs.data == .bool_literal) b.rhs.data.bool_literal.value else return CpuSet.initEmpty();
                const same = (lit == (b.op == .eq));
                return cpuNarrowedBy(b.lhs, if (same) polarity else !polarity);
            },
            else => return CpuSet.initEmpty(),
        },
        else => return CpuSet.initEmpty(),
    }
}

/// Reports each call or reference that the builder recorded without the
/// CPU features of its callee.
pub fn reportUnprovenCpu(self: *Lowering) void {
    const d = self.diagnostics orelse return;
    const saved = d.current_source_file;
    defer d.current_source_file = saved;
    for (self.builder.cpu_unproven.items) |u| {
        const caller = self.module.getFunction(u.func);
        if (caller.isComptimeOnly()) continue;
        const callee = self.module.getFunction(u.callee);
        d.current_source_file = caller.source_file;
        if (u.intrinsic_ref) {
            d.addFmt(.err, .{ .start = u.span.start, .end = u.span.end }, "'{s}' is an LLVM intrinsic and has no address: call it", .{self.module.types.getString(callee.name)});
            continue;
        }
        var missing: std.ArrayList(u16) = .empty;
        for (callee.cpu_features) |i| {
            if (!self.builder.cpu_baseline.isSet(i)) missing.append(self.alloc, i) catch {};
        }
        d.current_source_file = caller.source_file;
        const id = d.addFmtId(.err, .{ .start = u.span.start, .end = u.span.end }, "'{s}' needs the CPU features {s}, which are not proven here", .{
            self.module.types.getString(callee.name), featureList(missing.items, self.alloc),
        });
        d.addHelpFmt(id, .{ .start = u.span.start, .end = u.span.end }, null, "test them with 'if @cpu.has({s}) {{ … }}', or call from a function with '@cpu.enable({s})'", .{
            featureList(missing.items, self.alloc), featureList(missing.items, self.alloc),
        });
    }
}

/// True when `fd` enables features of another architecture than the
/// target's. Its body is not lowered: the function is a stub that no proven
/// call reaches.
pub fn enablesForeignArch(self: *Lowering, fd: *const ast.FnDecl) bool {
    const set = fd.cpu_enable orelse return false;
    const tc = self.target_config orelse return false;
    return targetArch(tc) != cpu_features.features[set.features[0]].arch;
}

/// False when `set` holds a feature of another architecture than the
/// target's: no branch under it is lowered. Null otherwise; a feature of the
/// target CPU folds to true only in emission, so `@run` (where `@cpu.has`
/// is false) still takes the portable branch.
pub fn staticCpuHas(self: *Lowering, set: ast.CpuFeatureSet) ?bool {
    const tc = self.target_config orelse return null;
    const target = targetArch(tc);
    for (set.features) |index| {
        if (cpu_features.features[index].arch != target) return false;
    }
    return null;
}
