const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const inst = @import("inst.zig");
const module_mod = @import("module.zig");
const cpu_proof = @import("cpu_proof.zig");

const TypeId = types.TypeId;
const TypeTable = types.TypeTable;
const Ref = inst.Ref;
const BlockId = inst.BlockId;
const FuncId = inst.FuncId;
const GlobalId = inst.GlobalId;
const ConstantValue = inst.ConstantValue;
const Op = inst.Op;
const Block = inst.Block;
const Function = inst.Function;
const Module = module_mod.Module;

/// An invariant of a well-formed SX-IR function. Types are compared as the
/// type table identifies them (`TypeTable.sameType`).
pub const Check = enum {
    /// The block's last instruction is not a terminator, or the block is empty.
    unterminated,
    /// A terminator stands before the block's last instruction.
    terminator_before_end,
    /// The block's ref range does not start where the ranges before it in ref
    /// order end, or runs past the last instruction. A well-formed function's
    /// ranges, in that order, tile the refs from its parameters to its last
    /// instruction.
    ref_ranges,
    /// A `br`, `cond_br` or `switch_br` passes a target block arguments whose
    /// count or types differ from its parameters, or names no block.
    branch_args,
    /// A `store`'s value type is not its pointer operand's pointee type.
    store_pointee,
    /// The operands of an arithmetic, bitwise or comparison op differ in type.
    operand_types,
    /// The instruction is typed `.unresolved` and is neither a `poison` nor
    /// an `awaiting`.
    unresolved,
    /// A `poison` stands, and no error has been reported or counted.
    poison,
    /// An `awaiting` stands, and the fold does not await.
    awaiting,
    /// The function's body is still being built.
    under_construction,
    /// A call, a function reference or a closure needs CPU features that
    /// its block does not prove (`cpu_proof`), and no error has been
    /// reported.
    cpu_unproven,
};

/// The recovery values the lowering's state lets a function hold.
pub const Allowed = struct {
    /// An error has been reported, or a pass with muted diagnostics counted one.
    poison: bool = false,
    /// The fold awaits a fact.
    awaiting: bool = false,
};

pub const Violation = struct {
    func: FuncId,
    /// Null for a check of the whole function.
    block: ?BlockId,
    /// The instruction's index in its block; null for an empty block or a
    /// check of the whole function.
    inst: ?u32,
    check: Check,
};

/// Violations, owned by the module's allocator.
pub const Violations = struct {
    alloc: Allocator,
    items: std.ArrayList(Violation) = .empty,

    pub fn deinit(self: *Violations) void {
        self.items.deinit(self.alloc);
    }

    fn add(self: *Violations, func: FuncId, block: ?BlockId, at: ?u32, check: Check) void {
        self.items.append(self.alloc, .{ .func = func, .block = block, .inst = at, .check = check }) catch unreachable;
    }
};

pub fn verifyFunction(module: *const Module, func: FuncId, allowed: Allowed) Violations {
    var out: Violations = .{ .alloc = module.alloc };
    verifyInto(&out, module, func, allowed);
    return out;
}

/// Every function, each one still under construction a violation.
pub fn verifyModule(module: *const Module, allowed: Allowed) Violations {
    var out: Violations = .{ .alloc = module.alloc };
    for (module.functions.items, 0..) |func, i| {
        const fid = FuncId.fromIndex(@intCast(i));
        if (func.under_construction) {
            out.add(fid, null, null, .under_construction);
            continue;
        }
        verifyInto(&out, module, fid, allowed);
        if (!allowed.poison) {
            const sites = cpu_proof.unprovenSites(module.alloc, module, fid);
            defer module.alloc.free(sites);
            for (sites) |site| {
                if (site.callee != .intrinsic_ref and func.isComptimeOnly() and func.comptime_role != .run_wrapper) continue;
                out.add(fid, site.block, site.index, .cpu_unproven);
            }
        }
    }
    return out;
}

/// `entry` and every function the comptime VM can reach from it: through a
/// call, a closure, a function reference, or a global an instruction names,
/// whose initializer refers to a function or whose run wrapper the VM runs.
/// It runs the checks whose answer can change after `Builder.finalize`,
/// which runs the others: each function still under construction, and each
/// recovery value `allowed` does not admit, is a violation. It reads each
/// body through its `summary`.
pub fn verifyReachable(module: *const Module, entry: FuncId, allowed: Allowed) Violations {
    var out: Violations = .{ .alloc = module.alloc };
    var reach = Reach.init(module);
    defer reach.deinit();
    reach.func(entry);
    while (reach.pending.pop()) |fid| {
        const func = module.getFunction(fid);
        if (func.under_construction) {
            out.add(fid, null, null, .under_construction);
            continue;
        }
        for (func.summary.recovery) |site| {
            const op = func.blocks.items[site.block.index()].insts.items[site.index].op;
            if (recoveryCheck(op, allowed)) |check| out.add(fid, site.block, site.index, check);
        }
        for (func.summary.names) |name| switch (name) {
            .func => |callee| reach.func(callee),
            .global => |gid| reach.global(gid),
        };
    }
    return out;
}

/// `fid`'s summary, owned by the module's allocator.
pub fn summarize(module: *const Module, fid: FuncId) Function.Summary {
    const alloc = module.alloc;
    var names: std.ArrayList(Function.Summary.Name) = .empty;
    var named: std.AutoHashMapUnmanaged(Function.Summary.Name, void) = .empty;
    defer named.deinit(alloc);
    var recovery: std.ArrayList(Function.RefSite) = .empty;
    for (module.getFunction(fid).blocks.items, 0..) |block, b| for (block.insts.items, 0..) |instruction, i| {
        const name: Function.Summary.Name = switch (instruction.op) {
            .call => |c| .{ .func = c.callee },
            .closure_create => |c| .{ .func = c.func },
            .func_ref => |f| .{ .func = f },
            .global_get, .global_addr => |g| .{ .global = g },
            .global_set => |g| .{ .global = g.global },
            .conformance_lookup => |c| .{ .global = c.table },
            .poison, .awaiting => {
                recovery.append(alloc, .{ .block = BlockId.fromIndex(@intCast(b)), .index = @intCast(i) }) catch unreachable;
                continue;
            },
            else => continue,
        };
        if (!(named.getOrPut(alloc, name) catch unreachable).found_existing) names.append(alloc, name) catch unreachable;
    };
    return .{
        .names = names.toOwnedSlice(alloc) catch unreachable,
        .recovery = recovery.toOwnedSlice(alloc) catch unreachable,
    };
}

/// Ends the compilation at the first of `found`'s violations, an internal
/// compiler error naming its function and check.
pub fn require(module: *const Module, found: Violations) void {
    const v = if (found.items.items.len > 0) found.items.items[0] else return;
    const name = module.types.getString(module.getFunction(v.func).name);
    if (v.block) |block| {
        if (v.inst) |at| std.debug.panic("internal compiler error: SX-IR function '{s}' fails the verifier's '{s}' check at instruction {d} of block {d}", .{ name, @tagName(v.check), at, block.index() });
        std.debug.panic("internal compiler error: SX-IR function '{s}' fails the verifier's '{s}' check at block {d}", .{ name, @tagName(v.check), block.index() });
    }
    std.debug.panic("internal compiler error: SX-IR function '{s}' fails the verifier's '{s}' check", .{ name, @tagName(v.check) });
}

/// The functions and globals a walk has reached, and the functions it has yet
/// to verify.
const Reach = struct {
    module: *const Module,
    funcs: std.DynamicBitSetUnmanaged,
    globals: std.DynamicBitSetUnmanaged,
    pending: std.ArrayList(FuncId) = .empty,

    fn init(module: *const Module) Reach {
        return .{
            .module = module,
            .funcs = std.DynamicBitSetUnmanaged.initEmpty(module.alloc, module.functions.items.len) catch unreachable,
            .globals = std.DynamicBitSetUnmanaged.initEmpty(module.alloc, module.globals.items.len) catch unreachable,
        };
    }

    fn deinit(self: *Reach) void {
        self.funcs.deinit(self.module.alloc);
        self.globals.deinit(self.module.alloc);
        self.pending.deinit(self.module.alloc);
    }

    fn func(self: *Reach, fid: FuncId) void {
        if (self.funcs.isSet(fid.index())) return;
        self.funcs.set(fid.index());
        self.pending.append(self.module.alloc, fid) catch unreachable;
    }

    fn global(self: *Reach, gid: GlobalId) void {
        if (self.globals.isSet(gid.index())) return;
        self.globals.set(gid.index());
        const g = self.module.globals.items[gid.index()];
        if (g.comptime_func) |fid| self.func(fid);
        if (g.init_val) |value| self.constant(value);
    }

    fn constant(self: *Reach, value: ConstantValue) void {
        switch (value) {
            .func_ref => |fid| self.func(fid),
            .vtable => |fids| for (fids) |slot| if (slot) |fid| self.func(fid),
            .aggregate => |elems| for (elems) |e| self.constant(e),
            .global_ref => |gid| self.global(gid),
            .int, .float, .boolean, .string, .null_val, .undef, .zeroinit => {},
        }
    }
};

fn verifyInto(out: *Violations, module: *const Module, fid: FuncId, allowed: Allowed) void {
    const func = module.getFunction(fid);
    if (func.blocks.items.len == 0) return;
    const alloc = module.alloc;

    // Each ref's type as the emitter and the VM number refs: parameters
    // first, then each block's instructions from its `first_ref`. A ref two
    // blocks claim keeps the first block's instruction.
    var inst_count: usize = 0;
    for (func.blocks.items) |block| inst_count += block.insts.items.len;
    const ref_types = alloc.alloc(?TypeId, func.params.len + inst_count) catch unreachable;
    defer alloc.free(ref_types);
    @memset(ref_types, null);
    for (func.params, 0..) |param, i| ref_types[i] = param.ty;
    for (func.blocks.items) |block| {
        for (block.insts.items, 0..) |instruction, i| {
            const ref = @as(usize, block.first_ref) + i;
            if (ref >= func.params.len and ref < ref_types.len and ref_types[ref] == null) ref_types[ref] = instruction.ty;
        }
    }
    const view: FunctionView = .{ .func = func, .table = &module.types, .ref_types = ref_types };

    for (func.blocks.items, 0..) |block, b| {
        const block_id = BlockId.fromIndex(@intCast(b));
        if (block.insts.items.len == 0) {
            out.add(fid, block_id, null, .unterminated);
            continue;
        }
        const last = block.insts.items.len - 1;
        for (block.insts.items, 0..) |instruction, i| {
            const at: u32 = @intCast(i);
            if (isTerminator(instruction.op)) {
                if (i != last) out.add(fid, block_id, at, .terminator_before_end);
            } else if (i == last) {
                out.add(fid, block_id, at, .unterminated);
            }
            if (!view.branchArgsFit(instruction.op)) out.add(fid, block_id, at, .branch_args);
            if (!view.storeFits(instruction.op)) out.add(fid, block_id, at, .store_pointee);
            if (!view.operandsAgree(instruction.op)) out.add(fid, block_id, at, .operand_types);
            switch (instruction.op) {
                .poison, .awaiting => if (recoveryCheck(instruction.op, allowed)) |check| out.add(fid, block_id, at, check),
                else => if (instruction.ty == .unresolved) out.add(fid, block_id, at, .unresolved),
            }
        }
    }

    verifyRefRanges(out, alloc, fid, func, ref_types.len);
}

/// Reports each non-empty block whose range does not start where the ranges
/// before it, in `first_ref` order, end, or runs past the last instruction.
fn verifyRefRanges(out: *Violations, alloc: Allocator, fid: FuncId, func: *const Function, ref_count: usize) void {
    var order = std.ArrayList(u32).empty;
    defer order.deinit(alloc);
    for (func.blocks.items, 0..) |block, b| {
        if (block.insts.items.len > 0) order.append(alloc, @intCast(b)) catch unreachable;
    }
    std.sort.pdq(u32, order.items, @as([]const Block, func.blocks.items), struct {
        fn lessThan(blocks: []const Block, a: u32, b: u32) bool {
            const fa = blocks[a].first_ref;
            const fb = blocks[b].first_ref;
            return fa < fb or (fa == fb and a < b);
        }
    }.lessThan);
    var next: usize = func.params.len;
    for (order.items) |b| {
        const block = func.blocks.items[b];
        if (block.first_ref != next or block.first_ref + block.insts.items.len > ref_count) {
            out.add(fid, BlockId.fromIndex(b), 0, .ref_ranges);
        }
        next = @max(next, @as(usize, block.first_ref) + block.insts.items.len);
    }
}

/// The check recovery value `op` fails when `allowed` does not admit it.
fn recoveryCheck(op: Op, allowed: Allowed) ?Check {
    return switch (op) {
        .poison => if (allowed.poison) null else .poison,
        .awaiting => if (allowed.awaiting) null else .awaiting,
        else => unreachable,
    };
}

fn isTerminator(op: Op) bool {
    return switch (op) {
        .br, .cond_br, .switch_br, .ret, .ret_void, .@"unreachable" => true,
        else => false,
    };
}

const FunctionView = struct {
    func: *const Function,
    table: *const TypeTable,
    ref_types: []const ?TypeId,

    fn refType(self: FunctionView, ref: Ref) ?TypeId {
        if (ref.isNone() or ref.index() >= self.ref_types.len) return null;
        return self.ref_types[ref.index()];
    }

    fn sameRefType(self: FunctionView, ref: Ref, ty: TypeId) bool {
        const ref_ty = self.refType(ref) orelse return false;
        return self.table.sameType(ref_ty, ty);
    }

    fn edgeFits(self: FunctionView, target: BlockId, args: []const Ref) bool {
        if (target.index() >= self.func.blocks.items.len) return false;
        const params = self.func.blocks.items[target.index()].params;
        if (params.len != args.len) return false;
        for (params, args) |param, arg| {
            if (!self.sameRefType(arg, param)) return false;
        }
        return true;
    }

    fn branchArgsFit(self: FunctionView, op: Op) bool {
        switch (op) {
            .br => |br| return self.edgeFits(br.target, br.args),
            .cond_br => |cb| return self.edgeFits(cb.then_target, cb.then_args) and self.edgeFits(cb.else_target, cb.else_args),
            .switch_br => |sw| {
                for (sw.cases) |case| if (!self.edgeFits(case.target, case.args)) return false;
                for (sw.category_cases) |case| if (!self.edgeFits(case.target, &.{})) return false;
                return self.edgeFits(sw.default, sw.default_args);
            },
            else => return true,
        }
    }

    fn storeFits(self: FunctionView, op: Op) bool {
        const st = switch (op) {
            .store => |st| st,
            else => return true,
        };
        const ptr_ty = self.refType(st.ptr) orelse return false;
        return switch (self.table.get(ptr_ty)) {
            .pointer => |p| self.sameRefType(st.val, p.pointee),
            else => false,
        };
    }

    fn operandsAgree(self: FunctionView, op: Op) bool {
        const bin = switch (op) {
            .add, .sub, .mul, .div, .mod => |bin| bin,
            .bit_and, .bit_or, .bit_xor, .shl, .shr => |bin| bin,
            .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |bin| bin,
            else => return true,
        };
        const lhs_ty = self.refType(bin.lhs) orelse return false;
        return self.sameRefType(bin.rhs, lhs_ty);
    }
};
