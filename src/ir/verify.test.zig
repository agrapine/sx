const std = @import("std");
const types = @import("types.zig");
const inst_mod = @import("inst.zig");
const mod_mod = @import("module.zig");
const verify = @import("verify.zig");
const errors = @import("../errors.zig");
const Lowering = @import("lower.zig").Lowering;

const TypeId = types.TypeId;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;
const Module = mod_mod.Module;
const Builder = mod_mod.Builder;
const Check = verify.Check;

const Expected = struct { block: ?u32, inst: ?u32, check: Check };

fn expectViolations(found: verify.Violations, func: FuncId, expected: []const Expected) !void {
    try std.testing.expectEqual(expected.len, found.items.items.len);
    for (expected, found.items.items) |want, got| {
        try std.testing.expectEqual(func, got.func);
        try std.testing.expectEqual(want.block, if (got.block) |b| b.index() else null);
        try std.testing.expectEqual(want.inst, got.inst);
        try std.testing.expectEqual(want.check, got.check);
    }
}

fn expectFunction(mod: *const Module, func: FuncId, allowed: verify.Allowed, expected: []const Expected) !void {
    var found = verify.verifyFunction(mod, func, allowed);
    defer found.deinit();
    try expectViolations(found, func, expected);
}

/// `(n: i64)`'s parameter list, in the module's arena: a function keeps the
/// slice it begins with.
fn paramN(mod: *Module) []const Function.Param {
    return mod.slice_arena.allocator().dupe(Function.Param, &.{.{ .name = mod.types.internString("n"), .ty = .i64 }}) catch unreachable;
}

/// `(n: i64) -> i64` through every op the verifier checks: a store, an add, a
/// comparison, and branches of each kind that pass block arguments.
fn buildWellFormed(b: *Builder) FuncId {
    const t = &b.module.types;
    const func = b.beginFunction(t.internString("well_formed"), paramN(b.module), .i64);
    const n = inst_mod.Ref.fromIndex(0);
    const entry = b.appendBlock(t.internString("entry"), &.{});
    const then_bb = b.appendBlock(t.internString("then"), &[_]TypeId{.i64});
    const else_bb = b.appendBlock(t.internString("else"), &.{});
    const merge = b.appendBlock(t.internString("merge"), &[_]TypeId{.i64});

    b.switchToBlock(entry);
    const slot = b.alloca(.i64);
    b.store(slot, n);
    const loaded = b.load(slot, .i64);
    const sum = b.add(loaded, n, .i64);
    const less = b.cmpLt(sum, n);
    b.condBr(less, then_bb, &.{sum}, else_bb, &.{});

    b.switchToBlock(then_bb);
    const passed = b.blockParam(then_bb, 0, .i64);
    b.br(merge, &.{passed});

    b.switchToBlock(else_bb);
    const case_args = b.module.slice_arena.allocator().dupe(inst_mod.Ref, &.{n}) catch unreachable;
    b.switchBr(n, &.{.{ .value = 0, .target = merge, .args = case_args }}, merge, &.{loaded});

    b.switchToBlock(merge);
    b.ret(b.blockParam(merge, 0, .i64), .i64);
    b.finalize();
    return func;
}

/// Begins `name() -> void` with its entry block current.
fn beginVoid(b: *Builder, name: []const u8) FuncId {
    const t = &b.module.types;
    const func = b.beginFunction(t.internString(name), &.{}, .void);
    b.switchToBlock(b.appendBlock(t.internString("entry"), &.{}));
    return func;
}

/// Ends the current body as `finalize` does but unverified: `finalize` stops
/// the compilation at a malformed function.
fn endUnverified(b: *Builder) void {
    const func = b.cursor.func.?;
    b.restoreCursor(.{});
    b.module.getFunctionMut(func).under_construction = false;
}

test "verifyModule reports nothing for well-formed functions and extern declarations" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    _ = b.declareExtern(mod.types.internString("puts"), &.{}, .i32);
    _ = buildWellFormed(&b);

    var found = verify.verifyModule(&mod, .{});
    defer found.deinit();
    try std.testing.expectEqual(@as(usize, 0), found.items.items.len);
}

test "verifyModule names the function each violation is in" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    _ = buildWellFormed(&b);
    const bad = beginVoid(&b, "bad");
    _ = b.constInt(1, .i64);
    endUnverified(&b);

    var found = verify.verifyModule(&mod, .{});
    defer found.deinit();
    try expectViolations(found, bad, &.{.{ .block = 0, .inst = 0, .check = .unterminated }});
}

test "verifyModule reports a function still under construction" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const open = beginVoid(&b, "open");
    b.retVoid();

    var found = verify.verifyModule(&mod, .{});
    defer found.deinit();
    try expectViolations(found, open, &.{.{ .block = null, .inst = null, .check = .under_construction }});
}

test "a block that does not end in a terminator, or is empty, is unterminated" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const func = beginVoid(&b, "f");
    _ = b.constInt(1, .i64);
    _ = b.appendBlock(mod.types.internString("empty"), &.{});
    endUnverified(&b);

    try expectFunction(&mod, func, .{}, &.{
        .{ .block = 0, .inst = 0, .check = .unterminated },
        .{ .block = 1, .inst = null, .check = .unterminated },
    });
}

test "a terminator before a block's last instruction is reported" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const func = beginVoid(&b, "f");
    b.retVoid();
    _ = b.constInt(1, .i64);
    b.retVoid();
    endUnverified(&b);

    try expectFunction(&mod, func, .{}, &.{.{ .block = 0, .inst = 0, .check = .terminator_before_end }});
}

test "a block entered again after another block's instructions breaks the ref ranges" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const func = beginVoid(&b, "f");
    const entry = b.cursor.block.?;
    const next = b.appendBlock(mod.types.internString("next"), &.{});
    _ = b.constInt(1, .i64);
    b.switchToBlock(next);
    _ = b.constInt(2, .i64);
    b.retVoid();
    b.switchToBlock(entry);
    b.br(next, &.{});
    endUnverified(&b);

    // `next` holds refs 1-2, leaving ref 0 to no range; `entry` now claims
    // refs 3-4 though the function's last ref is 3.
    try expectFunction(&mod, func, .{}, &.{
        .{ .block = 1, .inst = 0, .check = .ref_ranges },
        .{ .block = 0, .inst = 0, .check = .ref_ranges },
    });
}

test "a branch whose arguments differ from its target's parameters in type or count is reported" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const t = &mod.types;
    const func = b.beginFunction(t.internString("f"), paramN(&mod), .void);
    const entry = b.appendBlock(t.internString("entry"), &.{});
    const wide = b.appendBlock(t.internString("wide"), &[_]TypeId{.i64});
    const none = b.appendBlock(t.internString("none"), &.{});

    b.switchToBlock(entry);
    const narrow = b.constInt(1, .i32);
    b.condBr(b.constBool(true), wide, &.{narrow}, none, &.{});
    b.switchToBlock(wide);
    b.br(none, &.{});
    b.switchToBlock(none);
    b.switchBr(inst_mod.Ref.fromIndex(0), &.{.{ .value = 0, .target = wide, .args = &.{} }}, none, &.{});
    endUnverified(&b);

    try expectFunction(&mod, func, .{}, &.{
        .{ .block = 0, .inst = 2, .check = .branch_args },
        .{ .block = 2, .inst = 0, .check = .branch_args },
    });
}

test "a store whose value is not of its pointer's pointee type is reported" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const func = beginVoid(&b, "f");
    const slot = b.alloca(.i64);
    b.store(slot, b.constInt(1, .i32));
    b.retVoid();
    endUnverified(&b);

    try expectFunction(&mod, func, .{}, &.{.{ .block = 0, .inst = 2, .check = .store_pointee }});
}

test "an arithmetic op whose operands differ in type is reported" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const func = beginVoid(&b, "f");
    _ = b.add(b.constInt(1, .i64), b.constInt(2, .i32), .i64);
    b.retVoid();
    endUnverified(&b);

    try expectFunction(&mod, func, .{}, &.{.{ .block = 0, .inst = 2, .check = .operand_types }});
}

test "an instruction typed .unresolved is reported" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const func = beginVoid(&b, "f");
    _ = b.constUndef(.i64);
    b.retVoid();
    b.finalize();
    mod.getFunctionMut(func).blocks.items[0].insts.items[0].ty = .unresolved;

    try expectFunction(&mod, func, .{}, &.{.{ .block = 0, .inst = 0, .check = .unresolved }});
}

test "a poison in a lowering that has reported no error is a violation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var mod = Module.init(arena.allocator());
    defer mod.deinit();
    var diagnostics = errors.DiagnosticList.init(arena.allocator(), "", "test.sx");
    var lowering = Lowering.init(&mod);
    lowering.diagnostics = &diagnostics;
    const func = beginVoid(&lowering.builder, "f");
    _ = lowering.builder.poison(.unresolved);
    lowering.builder.retVoid();
    endUnverified(&lowering.builder);

    try expectFunction(&mod, func, lowering.allowedRecovery(), &.{.{ .block = 0, .inst = 0, .check = .poison }});
    diagnostics.add(.err, "reported", .{ .start = 0, .end = 0 });
    try expectFunction(&mod, func, lowering.allowedRecovery(), &.{});
}

test "an awaiting in a lowering whose fold does not await is a violation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var mod = Module.init(arena.allocator());
    defer mod.deinit();
    var lowering = Lowering.init(&mod);
    const func = beginVoid(&lowering.builder, "f");
    _ = lowering.builder.awaiting(.unresolved);
    lowering.builder.retVoid();
    endUnverified(&lowering.builder);

    lowering.expansion.folding = true;
    try expectFunction(&mod, func, lowering.allowedRecovery(), &.{.{ .block = 0, .inst = 0, .check = .awaiting }});
    lowering.expansion.awaited = "a name to be declared";
    try expectFunction(&mod, func, lowering.allowedRecovery(), &.{});
}

test "an evaluation reaches a body under construction, and a recovery value it does not admit, as violations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var mod = Module.init(arena.allocator());
    defer mod.deinit();
    var diagnostics = errors.DiagnosticList.init(arena.allocator(), "", "test.sx");
    diagnostics.add(.err, "reported", .{ .start = 0, .end = 0 });
    var lowering = Lowering.init(&mod);
    lowering.diagnostics = &diagnostics;
    lowering.installRecovery();
    const b = &lowering.builder;
    const t = &mod.types;

    _ = beginVoid(b, "unreached");
    _ = b.poison(.unresolved);
    b.retVoid();
    b.finalize();

    const init = beginVoid(b, "init");
    _ = b.poison(.unresolved);
    b.retVoid();
    b.finalize();
    const global = mod.addGlobal(.{ .name = t.internString("G"), .ty = .i64, .comptime_func = init });

    const outer = beginVoid(b, "outer");
    const run = mod.addFunction(Function.init(t.internString("run"), &.{}, .void));
    const outer_cursor = b.enterFunction(run);
    b.switchToBlock(b.appendBlock(t.internString("entry"), &.{}));
    _ = b.call(outer, &.{}, .void);
    _ = b.emit(.{ .global_get = global }, .i64);
    b.retVoid();
    b.finalize();
    b.restoreCursor(outer_cursor);

    const under_construction: verify.Violation = .{ .func = outer, .block = null, .inst = null, .check = .under_construction };
    var admitted = verify.verifyReachable(&mod, run, lowering.allowedRecovery());
    defer admitted.deinit();
    try std.testing.expectEqualSlices(verify.Violation, &.{under_construction}, admitted.items.items);

    var refused = verify.verifyReachable(&mod, run, .{});
    defer refused.deinit();
    try std.testing.expectEqualSlices(verify.Violation, &.{
        .{ .func = init, .block = inst_mod.BlockId.fromIndex(0), .inst = 0, .check = .poison },
        under_construction,
    }, refused.items.items);
}

test "verifyModule reports a call whose CPU features a path to it does not prove" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const features = [_]u16{0};
    const wide = b.beginFunction(mod.types.internString("wide"), &.{}, .void);
    mod.getFunctionMut(wide).cpu_features = &features;
    b.switchToBlock(b.appendBlock(mod.types.internString("entry"), &.{}));
    b.retVoid();
    b.finalize();

    // entry: cond_br c, proven, join (the true edge proves the feature)
    // proven: call wide; br join
    // join: call wide; ret
    const caller = b.beginFunction(mod.types.internString("caller"), &.{.{ .name = mod.types.internString("c"), .ty = .bool }}, .void);
    const entry = b.appendBlock(mod.types.internString("entry"), &.{});
    const proven = b.appendBlock(mod.types.internString("proven"), &.{});
    const join = b.appendBlock(mod.types.internString("join"), &.{});
    b.switchToBlock(entry);
    var edges: inst_mod.CpuEdges = .{ .then = inst_mod.CpuSet.initEmpty(), .@"else" = inst_mod.CpuSet.initEmpty() };
    edges.then.set(0);
    b.condBrCpu(inst_mod.Ref.fromIndex(0), proven, &.{}, join, &.{}, edges);
    b.switchToBlock(proven);
    _ = b.emit(.{ .call = .{ .callee = wide, .args = &.{} } }, .void);
    b.br(join, &.{});
    b.switchToBlock(join);
    _ = b.emit(.{ .call = .{ .callee = wide, .args = &.{} } }, .void);
    b.retVoid();
    b.finalize();

    var found = verify.verifyModule(&mod, .{});
    defer found.deinit();
    try expectViolations(found, caller, &.{.{ .block = 2, .inst = 0, .check = .cpu_unproven }});
}
