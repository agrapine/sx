//! The CPU features proven in a finished IR function. At the entry block they
//! are the target's baseline and the function's `@cpu.enable`. At another
//! block they are the intersection, over the edges that reach it, of what
//! holds before the edge and what a `cond_br` edge proves. A global's run
//! wrapper builds constant data, which any code reads: it proves the baseline
//! only.
const std = @import("std");
const inst = @import("inst.zig");
const module_mod = @import("module.zig");
const types = @import("types.zig");

const Module = module_mod.Module;
const CpuSet = inst.CpuSet;
const BlockId = inst.BlockId;
const FuncId = inst.FuncId;
const StringId = types.StringId;

/// A call, a function reference or a closure whose callee needs CPU features
/// that are not proven where it stands, or a reference of an `@intrinsic`.
pub const Site = struct {
    block: BlockId,
    index: u32,
    callee: Callee,
    /// The callee's features that are not proven. Empty for an
    /// `intrinsic_ref`.
    missing: CpuSet,

    pub const Callee = union(enum) {
        func: FuncId,
        /// A `.call_llvm_intrinsic` of the LLVM intrinsic of this name.
        intrinsic: StringId,
        /// A function reference of an `@intrinsic`, which has no address.
        intrinsic_ref: FuncId,
    };
};

/// The sites of `fid` that its proof does not cover, owned by `alloc`.
pub fn unprovenSites(alloc: std.mem.Allocator, module: *const Module, fid: FuncId) []Site {
    var out: std.ArrayList(Site) = .empty;
    const func = module.getFunction(fid);
    const blocks = func.blocks.items;
    if (blocks.len == 0) return &.{};
    const entry_sets = entrySets(alloc, module, fid);
    defer alloc.free(entry_sets);
    for (blocks, 0..) |block, b| {
        const proven = entry_sets[b] orelse continue;
        for (block.insts.items, 0..) |instruction, i| {
            const callee: Site.Callee, const needs: []const u16 = switch (instruction.op) {
                .call => |c| .{ .{ .func = c.callee }, module.getFunction(c.callee).cpu_features },
                .closure_create => |c| .{ .{ .func = c.func }, module.getFunction(c.func).cpu_features },
                .func_ref => |callee| if (module.getFunction(callee).llvm_intrinsic != null)
                    .{ .{ .intrinsic_ref = callee }, &.{} }
                else
                    .{ .{ .func = callee }, module.getFunction(callee).cpu_features },
                .call_llvm_intrinsic => |c| .{ .{ .intrinsic = c.name }, c.requires },
                else => continue,
            };
            var missing = CpuSet.initEmpty();
            for (needs) |f| {
                if (!proven.isSet(f)) missing.set(f);
            }
            if (callee == .intrinsic_ref or missing.count() != 0) out.append(alloc, .{
                .block = .fromIndex(@intCast(b)),
                .index = @intCast(i),
                .callee = callee,
                .missing = missing,
            }) catch unreachable;
        }
    }
    return out.toOwnedSlice(alloc) catch unreachable;
}

/// The features proven at the entry of each block of `fid`, null for a block
/// that no edge from the entry reaches. Owned by `alloc`.
pub fn entrySets(alloc: std.mem.Allocator, module: *const Module, fid: FuncId) []?CpuSet {
    const func = module.getFunction(fid);
    const blocks = func.blocks.items;
    const sets = alloc.alloc(?CpuSet, blocks.len) catch unreachable;
    @memset(sets, null);
    if (blocks.len == 0) return sets;
    var entry = module.cpu_baseline;
    const builds_constant_data = func.initializes != null;
    if (!builds_constant_data) entry.setUnion(inst.cpuSetOf(func.cpu_features));
    sets[0] = entry;

    var pending: std.ArrayList(u32) = .empty;
    defer pending.deinit(alloc);
    var queued = std.DynamicBitSetUnmanaged.initEmpty(alloc, blocks.len) catch unreachable;
    defer queued.deinit(alloc);
    pending.append(alloc, 0) catch unreachable;
    queued.set(0);
    while (pending.pop()) |b| {
        queued.unset(b);
        const here = sets[b].?;
        const insts = blocks[b].insts.items;
        if (insts.len == 0) continue;
        const Visit = struct {
            sets: []?CpuSet,
            pending: *std.ArrayList(u32),
            queued: *std.DynamicBitSetUnmanaged,
            alloc: std.mem.Allocator,

            fn edge(v: @This(), target: BlockId, proven: CpuSet) void {
                const t = target.index();
                const next = if (v.sets[t]) |old| old.intersectWith(proven) else proven;
                if (v.sets[t]) |old| {
                    if (old.eql(next)) return;
                }
                v.sets[t] = next;
                if (!v.queued.isSet(t)) {
                    v.queued.set(t);
                    v.pending.append(v.alloc, t) catch unreachable;
                }
            }
        };
        const visit: Visit = .{ .sets = sets, .pending = &pending, .queued = &queued, .alloc = alloc };
        switch (insts[insts.len - 1].op) {
            .br => |br| visit.edge(br.target, here),
            .cond_br => |c| {
                var then_set = here;
                var else_set = here;
                if (c.cpu) |edges| {
                    if (!builds_constant_data) {
                        then_set.setUnion(edges.then);
                        else_set.setUnion(edges.@"else");
                    }
                }
                visit.edge(c.then_target, then_set);
                visit.edge(c.else_target, else_set);
            },
            .switch_br => |sw| {
                visit.edge(sw.default, here);
                for (sw.cases) |case| visit.edge(case.target, here);
                for (sw.category_cases) |case| visit.edge(case.target, here);
            },
            else => {},
        }
    }
    return sets;
}
