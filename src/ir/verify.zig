const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const inst = @import("inst.zig");
const module_mod = @import("module.zig");

const TypeId = types.TypeId;
const TypeTable = types.TypeTable;
const Ref = inst.Ref;
const BlockId = inst.BlockId;
const FuncId = inst.FuncId;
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
    /// The instruction is typed `.unresolved`.
    unresolved,
    /// The instruction is a `placeholder`.
    placeholder,
};

pub const Violation = struct {
    func: FuncId,
    block: BlockId,
    /// The instruction's index in its block; null for an empty block.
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

    fn add(self: *Violations, func: FuncId, block: BlockId, at: ?u32, check: Check) void {
        self.items.append(self.alloc, .{ .func = func, .block = block, .inst = at, .check = check }) catch unreachable;
    }
};

pub fn verifyFunction(module: *const Module, func: FuncId) Violations {
    var out: Violations = .{ .alloc = module.alloc };
    verifyInto(&out, module, func);
    return out;
}

pub fn verifyModule(module: *const Module) Violations {
    var out: Violations = .{ .alloc = module.alloc };
    for (0..module.functions.items.len) |i| verifyInto(&out, module, FuncId.fromIndex(@intCast(i)));
    return out;
}

fn verifyInto(out: *Violations, module: *const Module, fid: FuncId) void {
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
            if (instruction.ty == .unresolved) out.add(fid, block_id, at, .unresolved);
            if (instruction.op == .placeholder) out.add(fid, block_id, at, .placeholder);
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
