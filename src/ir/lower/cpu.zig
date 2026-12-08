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
const lower_decl = @import("decl.zig");
const llvm = @import("../../llvm_api.zig");
const lower = @import("../lower.zig");

const Lowering = lower.Lowering;
const Node = ast.Node;
const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;
const CpuSet = mod_mod.CpuSet;
const cpu_proof = @import("../cpu_proof.zig");
const static_branch = @import("../static_branch.zig");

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

/// Copies the attributes of `fd` to its IR function: its `@align` and
/// `@section`, and the `@cpu.require` of an `@intrinsic` or the `@cpu.enable`
/// of a body.
pub fn applyFnDeclAttrs(self: *Lowering, fd: *const ast.FnDecl, fid: FuncId) void {
    lower_decl.placeFunction(self, fd, fid);
    const set = fd.cpu_enable orelse fd.cpu_require orelse return;
    const func = self.module.getFunctionMut(fid);
    func.cpu_features = set.features;
}

/// Refuses `@cpu.enable` where the function's entry is not an SX call that
/// lowering proves, and features that the target cannot enable per function.
pub fn validateCpuEnable(self: *Lowering, fd: *const ast.FnDecl, name: []const u8) void {
    const set = fd.cpu_enable orelse return;
    const d = self.diagnostics orelse return;
    const why: ?[]const u8 = if (std.mem.eql(u8, name, "main") or std.mem.eql(u8, name, "JNI_OnLoad") or std.mem.startsWith(u8, name, "Java_"))
        "an entry point that the OS calls"
    else if (fd.extern_export != .none)
        "an '@extern' or '@export' function"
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
    if (fd.abi == .c or fd.abi == .win64) if (tc.baselineVectorBytes()) |limit| {
        const ret_wide = holdsVectorWiderThan(self, self.resolveReturnType(fd), limit);
        var param_wide = false;
        for (fd.params) |*p| {
            if (holdsVectorWiderThan(self, self.resolveParamType(p), limit)) param_wide = true;
        }
        if (ret_wide or param_wide)
            d.addFmt(.err, set.span, "'@cpu.enable' is not allowed on an '@abi(.{s})' function that takes or returns a vector wider than {d} bytes: the C convention places it by the CPU features of each side", .{ @tagName(fd.abi), limit });
    };
    if (tc.isWasm()) for (set.features) |index| {
        const f = cpu_features.features[index];
        if (f.arch == .wasm and !(tc.baselineHasFeature(f.llvm_name.ptr) orelse false))
            d.addFmt(.err, set.span, "WebAssembly cannot enable '.wasm.{s}' in one function: build with a '--cpu' that has it", .{f.sx_name});
    };
}

/// Refuses `@cpu.enable` on the methods of an `impl` and of an
/// `@OpenVariant`: a call through a protocol value or an open set dispatches
/// through a table, where no caller proves the features.
pub fn refuseCpuEnableMethods(self: *Lowering, decls: []const *const Node) void {
    if (self.diagnostics == null) return;
    var namespaces = ast.DeclLists.init(self.alloc);
    defer namespaces.deinit();
    var seen = std.AutoHashMap(*const Node, void).init(self.alloc);
    defer seen.deinit();
    refuseCpuEnableMethodsIn(self, decls, &namespaces, &seen);
}

fn refuseCpuEnableMethodsIn(
    self: *Lowering,
    decls: []const *const Node,
    namespaces: *ast.DeclLists,
    seen: *std.AutoHashMap(*const Node, void),
) void {
    for (decls) |decl| {
        switch (decl.data) {
            .impl_block => |ib| {
                const gop = seen.getOrPut(decl) catch @panic("out of memory");
                if (!gop.found_existing) refuseCpuEnableIn(self, decl, ib.methods, "an 'impl' method");
            },
            .struct_decl => |sd| if (sd.open_variant_of != null) {
                const gop = seen.getOrPut(decl) catch @panic("out of memory");
                if (!gop.found_existing) refuseCpuEnableIn(self, decl, sd.methods, "a method of an '@OpenVariant'");
            },
            .const_decl => |cd| switch (cd.value.data) {
                .struct_decl => |sd| if (sd.open_variant_of != null) {
                    const gop = seen.getOrPut(decl) catch @panic("out of memory");
                    if (!gop.found_existing) refuseCpuEnableIn(self, decl, sd.methods, "a method of an '@OpenVariant'");
                },
                else => {},
            },
            .namespace_decl => |ns| if (namespaces.enter(ns.decls)) refuseCpuEnableMethodsIn(self, ns.decls, namespaces, seen),
            .scope_decl => |scope| if (namespaces.enter(scope.decls)) refuseCpuEnableMethodsIn(self, scope.decls, namespaces, seen),
            else => {},
        }
    }
}

fn refuseCpuEnableIn(self: *Lowering, decl: *const Node, methods: []const *Node, what: []const u8) void {
    const d = self.diagnostics orelse return;
    for (methods) |m| {
        if (m.data != .fn_decl) continue;
        const set = m.data.fn_decl.cpu_enable orelse continue;
        self.setDeclarationContext(decl);
        d.addFmt(.err, set.span, "'@cpu.enable' is not allowed on {s}: its callers cannot prove the features", .{what});
    }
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

/// True when `ty` holds a vector whose size, rounded up to a power of two,
/// is more than `limit` bytes.
fn holdsVectorWiderThan(self: *Lowering, ty: TypeId, limit: u64) bool {
    if (ty.isBuiltin()) return false;
    switch (self.module.types.get(ty)) {
        .vector => |v| {
            const bytes = self.module.types.typeSizeBytes(v.element) * v.length;
            return std.math.ceilPowerOfTwo(u64, @intCast(bytes)) catch unreachable > limit;
        },
        .array => |a| return holdsVectorWiderThan(self, a.element, limit),
        .@"struct" => |st| {
            for (st.fields) |f| {
                if (holdsVectorWiderThan(self, f.ty, limit)) return true;
            }
            return false;
        },
        else => return false,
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
    for (fd.params, params.items, 0..) |p, param, i| {
        const imm = i < 64 and (imm_mask >> @intCast(i)) & 1 == 1;
        const wide = if (self.module.types.integerLayout(param.ty)) |layout| layout.width > 64 else false;
        if (imm and wide) {
            if (d) |diags| diags.addFmt(.err, p.type_expr.span, "an immediate of '{s}' is at most 64 bits wide", .{intrinsic_name});
            ok = false;
        } else if (imm and !p.is_comptime) {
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
    func.llvm_imm_mask = imm_mask;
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

/// A call of an `@intrinsic`: the immediates fold to constants of their
/// parameter types, and the call is `.call_llvm_intrinsic`. `order` is the
/// written order of a named call's argument positions.
pub fn lowerLlvmIntrinsicCall(self: *Lowering, fd: *const ast.FnDecl, call_node: *const ast.Call, order: ?[]const usize) Ref {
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
    for (0..fd.params.len) |n| {
        const i = if (order) |o| o[n] else n;
        const p = fd.params[i];
        const arg = call_node.args[i];
        const param = func.params[i];
        const out = &args[i];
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
    return self.builder.emit(.{ .call_llvm_intrinsic = .{ .callee = fid, .args = args } }, func.ret);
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
/// `and`, `or`, and a comparison with `true` or `false`.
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
                const lit, const operand = if (b.rhs.data == .bool_literal)
                    .{ b.rhs.data.bool_literal.value, b.lhs }
                else if (b.lhs.data == .bool_literal)
                    .{ b.lhs.data.bool_literal.value, b.rhs }
                else
                    return CpuSet.initEmpty();
                const same = (lit == (b.op == .eq));
                return cpuNarrowedBy(operand, if (same) polarity else !polarity);
            },
            else => return CpuSet.initEmpty(),
        },
        else => return CpuSet.initEmpty(),
    }
}

/// Reports each call, function reference or closure whose callee's CPU
/// features are not proven where it stands, and each reference of an
/// `@intrinsic`.
pub fn reportUnprovenCpu(self: *Lowering) void {
    const d = self.diagnostics orelse return;
    const saved = d.current_source_file;
    defer d.current_source_file = saved;
    for (self.module.functions.items, 0..) |*caller, fi| {
        if (caller.under_construction or caller.blocks.items.len == 0) continue;
        const sites = cpu_proof.unprovenSites(self.alloc, self.module, FuncId.fromIndex(@intCast(fi)));
        for (sites) |site| {
            if (site.callee != .intrinsic_ref and caller.isComptimeOnly() and caller.comptime_role != .run_wrapper) continue;
            const span = caller.blocks.items[site.block.index()].insts.items[site.index].span;
            const at: ast.Span = .{ .start = span.start, .end = span.end };
            d.current_source_file = caller.source_file;
            const name = switch (site.callee) {
                .intrinsic_ref => |fid| {
                    d.addFmt(.err, at, "'{s}' is an LLVM intrinsic and has no address: call it", .{self.module.types.getString(self.module.getFunction(fid).name)});
                    continue;
                },
                .func => |fid| self.module.types.getString(self.module.getFunction(fid).name),
            };
            var missing: std.ArrayList(u16) = .empty;
            var it = site.missing.iterator(.{});
            while (it.next()) |i| missing.append(self.alloc, @intCast(i)) catch {};
            const list = featureList(missing.items, self.alloc);
            if (caller.initializes != null) {
                d.addFmt(.err, at, "'{s}' needs the CPU features {s}, and a global's initializer proves only the target's baseline", .{ name, list });
                continue;
            }
            if (caller.comptime_role == .run_wrapper) {
                d.addFmt(.err, at, "'{s}' needs the CPU features {s}, and '@run' proves only the target's baseline", .{ name, list });
                continue;
            }
            const id = d.addFmtId(.err, at, "'{s}' needs the CPU features {s}, which are not proven here", .{ name, list });
            d.addHelpFmt(id, at, null, "test them with 'if @cpu.has({s}) {{ … }}', or call from a function with '@cpu.enable({s})'", .{ list, list });
        }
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

/// The outcome of `cond` that is decided before the program runs
/// (`static_branch`). A feature of the target CPU folds to true only in
/// emission, so `@run` (where `@cpu.has` is false) still takes the portable
/// branch.
pub fn staticBranchOutcome(self: *Lowering, cond: *const Node) ?bool {
    return static_branch.staticBranchOutcome(cond, cpuArch(self));
}

/// The architecture of the target's CPU features, or null without a target.
pub fn cpuArch(self: *Lowering) ?cpu_features.Arch {
    return targetArch(self.target_config orelse return null);
}

/// The `cond_br` edges of a branch on `cond`.
pub fn cpuEdges(cond: *const Node) inst_mod.CpuEdges {
    return .{ .then = cpuNarrowedBy(cond, true), .@"else" = cpuNarrowedBy(cond, false) };
}

/// True when `cond` being `polarity` proves a feature of another
/// architecture than the target's: no run reaches a branch under it, which
/// is not lowered.
pub fn narrowsToForeignArch(self: *Lowering, cond: *const Node, polarity: bool) bool {
    const arch = cpuArch(self) orelse return false;
    var it = cpuNarrowedBy(cond, polarity).iterator(.{});
    while (it.next()) |i| {
        if (cpu_features.features[i].arch != arch) return true;
    }
    return false;
}
