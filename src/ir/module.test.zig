const std = @import("std");
const types = @import("types.zig");
const inst_mod = @import("inst.zig");
const mod_mod = @import("module.zig");
const ast = @import("../ast.zig");

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const BlockId = inst_mod.BlockId;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;
const GlobalId = inst_mod.GlobalId;
const Module = mod_mod.Module;
const Builder = mod_mod.Builder;

test "Builder: build add(a: i64, b: i64) -> i64" {
    const alloc = std.testing.allocator;
    var mod = Module.init(alloc);
    defer mod.deinit();

    var b = Builder.init(&mod);

    const name_add = mod.types.internString("add");
    const name_a = mod.types.internString("a");
    const name_b = mod.types.internString("b");
    const name_entry = mod.types.internString("entry");

    const params = &[_]Function.Param{
        .{ .name = name_a, .ty = .i64 },
        .{ .name = name_b, .ty = .i64 },
    };
    const func_id = b.beginFunction(name_add, params, .i64);

    const entry = b.appendBlock(name_entry, &.{});
    b.switchToBlock(entry);

    // Load params (in real lowering, params are block params of entry)
    const a_ref = b.constInt(0, .i64); // placeholder for param a
    const b_ref = b.constInt(0, .i64); // placeholder for param b
    const sum = b.add(a_ref, b_ref, .i64);
    b.ret(sum, .i64);

    b.finalize();

    // Verify
    const func = mod.getFunction(func_id);
    try std.testing.expectEqual(@as(usize, 2), func.params.len);
    try std.testing.expectEqual(TypeId.i64, func.ret);
    try std.testing.expectEqual(@as(usize, 1), func.blocks.items.len);

    const blk = &func.blocks.items[0];
    try std.testing.expectEqual(@as(usize, 4), blk.insts.items.len); // 2 consts + add + ret
}

test "Builder: conditional branch" {
    const alloc = std.testing.allocator;
    var mod = Module.init(alloc);
    defer mod.deinit();

    var b = Builder.init(&mod);

    const name_fn = mod.types.internString("test_fn");
    const name_entry = mod.types.internString("entry");
    const name_then = mod.types.internString("then");
    const name_else = mod.types.internString("else");
    const name_merge = mod.types.internString("merge");

    _ = b.beginFunction(name_fn, &.{}, .i32);

    const entry = b.appendBlock(name_entry, &.{});
    const then_bb = b.appendBlock(name_then, &.{});
    const else_bb = b.appendBlock(name_else, &.{});
    const merge_bb = b.appendBlock(name_merge, &[_]TypeId{.i32});

    b.switchToBlock(entry);
    const cond = b.constBool(true);
    b.condBr(cond, then_bb, &.{}, else_bb, &.{});

    b.switchToBlock(then_bb);
    const v1 = b.constInt(42, .i32);
    b.br(merge_bb, &.{v1});

    b.switchToBlock(else_bb);
    const v2 = b.constInt(0, .i32);
    b.br(merge_bb, &.{v2});

    b.switchToBlock(merge_bb);
    const result = b.emit(.{ .block_param = .{ .block = merge_bb, .param_index = 0 } }, .i32);
    b.ret(result, .i32);

    b.finalize();

    // Verify: 4 blocks, correct instruction counts
    const func = mod.getFunction(@enumFromInt(0));
    try std.testing.expectEqual(@as(usize, 4), func.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 2), func.blocks.items[0].insts.items.len); // const_bool + cond_br
    try std.testing.expectEqual(@as(usize, 2), func.blocks.items[1].insts.items.len); // const_int + br
    try std.testing.expectEqual(@as(usize, 2), func.blocks.items[2].insts.items.len); // const_int + br
    try std.testing.expectEqual(@as(usize, 2), func.blocks.items[3].insts.items.len); // block_param + ret
}

test "Module: globals" {
    const alloc = std.testing.allocator;
    var mod = Module.init(alloc);
    defer mod.deinit();

    const name = mod.types.internString("counter");
    const id = mod.addGlobal(.{
        .name = name,
        .ty = .i32,
        .init_val = .{ .int = 0 },
    });

    try std.testing.expectEqual(GlobalId.fromIndex(0), id);
    try std.testing.expectEqual(TypeId.i32, mod.globals.items[0].ty);
}

test "Builder.constFloatInfo reads a const_float back, null for non-floats" {
    const alloc = std.testing.allocator;
    var mod = Module.init(alloc);
    defer mod.deinit();

    var b = Builder.init(&mod);
    const name = mod.types.internString("f");
    const entry_name = mod.types.internString("entry");
    _ = b.beginFunction(name, &.{}, .void);
    const entry = b.appendBlock(entry_name, &.{});
    b.switchToBlock(entry);

    // A const_float reads back its value (the implicit float→int rule consults
    // this to fold an integral literal / locate a non-integral one).
    const fref = b.constFloat(4.0, .f64);
    const info = b.constFloatInfo(fref) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 4.0), info.value);

    // A non-float instruction is not a const_float — null.
    const iref = b.constInt(7, .i64);
    try std.testing.expect(b.constFloatInfo(iref) == null);

    b.retVoid();
    b.finalize();
}

test "Builder.getRefOp returns the defining op, null for params/out-of-range" {
    const alloc = std.testing.allocator;
    var mod = Module.init(alloc);
    defer mod.deinit();

    var b = Builder.init(&mod);
    const name = mod.types.internString("f");
    const entry_name = mod.types.internString("entry");
    const param_name = mod.types.internString("p");
    _ = b.beginFunction(name, &[_]Function.Param{.{ .name = param_name, .ty = .i64 }}, .void);
    const entry = b.appendBlock(entry_name, &.{});
    b.switchToBlock(entry);

    // A load's defining op carries the pointer it read through — the
    // protocol-erasure borrow derives its address from this instead of
    // re-lowering (and re-evaluating) the operand AST.
    const slot = b.alloca(.i64);
    const loaded = b.load(slot, .i64);
    const op = b.getRefOp(loaded) orelse return error.TestUnexpectedResult;
    try std.testing.expect(op == .load);
    try std.testing.expectEqual(slot, op.load.operand);

    // A function parameter has no defining instruction.
    try std.testing.expect(b.getRefOp(Ref.fromIndex(0)) == null);
    // An out-of-range ref has none either.
    try std.testing.expect(b.getRefOp(Ref.fromIndex(9999)) == null);

    b.retVoid();
    b.finalize();
}

var walker_decl: ast.RuntimeClassDecl = .{ .name = "W", .runtime_path = "W", .runtime = .objc_class };

fn expectAncestors(mod: *const Module, start: []const u8, expected: []const []const u8) !void {
    // Larger than any cache below, so `cache.len` is not what bounds the walk.
    var out: [8]Module.ObjcDefinedClassEntry = undefined;
    const n = mod.objcDefinedAncestors(start, &out);
    try std.testing.expectEqual(expected.len, n);
    for (expected, out[0..n]) |want, got| try std.testing.expectEqualStrings(want, got.name);
}

test "objcDefinedAncestors starts at the name given, not at its parent" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();

    mod.appendObjcDefinedClass("A", &walker_decl);
    mod.setObjcDefinedClassParent("A", "B");
    mod.appendObjcDefinedClass("B", &walker_decl);
    mod.setObjcDefinedClassParent("B", "NSObject");

    try expectAncestors(&mod, "B", &.{"B"});
}

test "objcDefinedAncestors follows the chain past the first parent" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();

    mod.appendObjcDefinedClass("A", &walker_decl);
    mod.setObjcDefinedClassParent("A", "B");
    mod.appendObjcDefinedClass("B", &walker_decl);
    mod.setObjcDefinedClassParent("B", "C");
    mod.appendObjcDefinedClass("C", &walker_decl);
    mod.setObjcDefinedClassParent("C", "NSObject");

    try expectAncestors(&mod, "B", &.{ "B", "C" });
}

test "objcDefinedAncestors visits a cycle's names once, not until the buffer fills" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();

    mod.appendObjcDefinedClass("A", &walker_decl);
    mod.setObjcDefinedClassParent("A", "B");
    mod.appendObjcDefinedClass("B", &walker_decl);
    mod.setObjcDefinedClassParent("B", "A");
    mod.appendObjcDefinedClass("C", &walker_decl);
    mod.setObjcDefinedClassParent("C", "NSObject");

    try expectAncestors(&mod, "B", &.{ "B", "A" });
}

test "category switch owns descriptor slices and integer reader retains its typed operand" {
    var m = Module.init(std.testing.allocator);
    defer m.deinit();
    var b = Builder.init(&m);
    const fid = b.beginFunction(.empty, &.{.{ .name = .empty, .ty = .any }}, .u64);
    const entry = b.appendBlock(.empty, &.{});
    const yes = b.appendBlock(.empty, &.{});
    const no = b.appendBlock(.empty, &.{});
    b.switchToBlock(entry);
    const tag = b.structGet(Ref.fromIndex(0), 1, .type_value);
    var descriptors = [_]inst_mod.SwitchBranch.CategoryCase{.{ .category = .unsigned, .target = yes }};
    b.categorySwitchBr(tag, &.{}, &descriptors, no);
    descriptors[0].target = no;
    b.switchToBlock(yes);
    const result = b.callBuiltin(.read_integer, &.{Ref.fromIndex(0)}, .u64);
    try std.testing.expectEqual(TypeId.any, b.getRefType(Ref.fromIndex(0)));
    try std.testing.expectEqual(TypeId.u64, b.getRefType(result));
    b.ret(result, .u64);
    b.switchToBlock(no);
    b.emitUnreachable();
    b.finalize();
    const function = m.getFunction(fid);
    const sw = function.blocks.items[entry.index()].insts.items[1].op.switch_br;
    try std.testing.expectEqual(yes, sw.category_cases[0].target);
    try std.testing.expectEqual(@as(usize, 0), function.blocks.items[yes.index()].params.len);
}

test "a ref answers its type and op after its block is left and entered again" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    _ = b.beginFunction(mod.types.internString("f"), &.{}, .void);
    const first = b.appendBlock(.empty, &.{});
    const second = b.appendBlock(.empty, &.{});

    b.switchToBlock(first);
    const a = b.constInt(1, .i32);
    b.switchToBlock(second);
    const c = b.constBool(true);
    b.switchToBlock(first);
    const d = b.constFloat(2.5, .f64);

    try std.testing.expectEqual(TypeId.i32, b.getRefType(a));
    try std.testing.expectEqual(@as(i64, 1), b.getRefOp(a).?.const_int);
    try std.testing.expectEqual(TypeId.bool, b.getRefType(c));
    try std.testing.expectEqual(@as(f64, 2.5), b.constFloatInfo(d).?.value);
}

test "a parameter answers its declared type, and a block parameter its own type and op" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const params = [_]Function.Param{
        .{ .name = mod.types.internString("p"), .ty = .i64 },
        .{ .name = mod.types.internString("q"), .ty = .f32 },
    };
    _ = b.beginFunction(mod.types.internString("f"), &params, .i32);
    const entry = b.appendBlock(.empty, &.{});
    const join = b.appendBlock(.empty, &[_]TypeId{.u8});

    b.switchToBlock(entry);
    b.br(join, &.{b.constInt(3, .u8)});
    b.switchToBlock(join);
    const bp = b.blockParam(join, 0, .u8);

    try std.testing.expectEqual(TypeId.i64, b.getRefType(Ref.fromIndex(0)));
    try std.testing.expectEqual(TypeId.f32, b.getRefType(Ref.fromIndex(1)));
    try std.testing.expect(b.getRefOp(Ref.fromIndex(1)) == null);
    try std.testing.expectEqual(TypeId.u8, b.getRefType(bp));
    const op = b.getRefOp(bp).?.block_param;
    try std.testing.expectEqual(join, op.block);
    try std.testing.expectEqual(@as(u32, 0), op.param_index);
    b.ret(b.constInt(0, .i32), .i32);
    b.finalize();
}

test "a function discarded to a stub is lowered again with its refs from the new body" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const name = mod.types.internString("f");
    const params = [_]Function.Param{.{ .name = mod.types.internString("p"), .ty = .i64 }};

    const fid = b.beginFunction(name, &params, .void);
    b.switchToBlock(b.appendBlock(.empty, &.{}));
    _ = b.constInt(1, .i32);
    const discarded = b.constInt(2, .i32);
    b.retVoid();
    b.finalize();

    mod.discardToStub(fid);
    const stub = mod.getFunction(fid);
    try std.testing.expect(stub.is_extern);
    try std.testing.expectEqual(inst_mod.Function.Linkage.external, stub.linkage);
    try std.testing.expectEqual(@as(usize, 0), stub.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 0), stub.refs.items.len);

    try std.testing.expectEqual(fid, b.beginFunction(name, &params, .void));
    b.switchToBlock(b.appendBlock(.empty, &.{}));
    const again = b.constBool(false);
    try std.testing.expectEqual(Ref.fromIndex(1), again);
    try std.testing.expectEqual(TypeId.bool, b.getRefType(again));
    try std.testing.expectEqual(TypeId.unresolved, b.getRefType(discarded));
    b.retVoid();
    b.finalize();
}

test "a stub put back with restoreStub takes a second body whose refs answer from its own table" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const fid = b.declareExtern(mod.types.internString("f"), &.{}, .void);
    const stub = mod.getFunction(fid).*;

    mod.promoteStub(fid);
    _ = b.enterFunction(fid);
    b.switchToBlock(b.appendBlock(.empty, &.{}));
    const first = b.constInt(1, .i32);
    const later = b.constInt(2, .i32);
    try std.testing.expectEqual(TypeId.i32, b.getRefType(later));
    b.retVoid();
    b.finalize();

    mod.restoreStub(fid, stub);
    try std.testing.expect(mod.getFunction(fid).is_extern);
    try std.testing.expectEqual(@as(usize, 0), mod.getFunction(fid).refs.items.len);

    mod.promoteStub(fid);
    _ = b.enterFunction(fid);
    b.switchToBlock(b.appendBlock(.empty, &.{}));
    const second = b.constFloat(3.5, .f64);
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(TypeId.f64, b.getRefType(second));
    try std.testing.expectEqual(@as(f64, 3.5), b.constFloatInfo(second).?.value);
    try std.testing.expectEqual(TypeId.unresolved, b.getRefType(later));
    b.retVoid();
    b.finalize();
}

fn giveBody(b: *Builder) void {
    b.switchToBlock(b.appendBlock(.empty, &.{}));
    b.retVoid();
    b.finalize();
}

test "beginFunction upgrades the first of two same-name stubs, then the second" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const name = mod.types.internString("f");
    const first = b.declareExtern(name, &.{}, .void);
    const second = b.declareExtern(name, &.{}, .void);

    try std.testing.expectEqual(first, b.beginFunction(name, &.{}, .void));
    giveBody(&b);
    try std.testing.expect(!mod.getFunction(first).is_extern);
    try std.testing.expect(mod.getFunction(second).is_extern);
    try std.testing.expectEqual(second, b.beginFunction(name, &.{}, .void));
    giveBody(&b);
    try std.testing.expect(mod.firstStub(name) == null);
}

test "a stub discarded after its upgrade is upgraded again before a later same-name stub" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const name = mod.types.internString("f");
    const first = b.declareExtern(name, &.{}, .void);
    const second = b.declareExtern(name, &.{}, .void);

    try std.testing.expectEqual(first, b.beginFunction(name, &.{}, .void));
    giveBody(&b);
    mod.discardToStub(first);
    try std.testing.expectEqual(first, mod.firstStub(name).?);
    try std.testing.expectEqual(first, b.beginFunction(name, &.{}, .void));
    giveBody(&b);
    try std.testing.expectEqual(second, mod.firstStub(name).?);
}

test "a stub promoted, put back with restoreStub, and promoted again is indexed only while it is a stub" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const name = mod.types.internString("f");
    const fid = b.declareExtern(name, &.{}, .void);
    const stub = mod.getFunction(fid).*;

    mod.promoteStub(fid);
    try std.testing.expect(mod.firstStub(name) == null);
    _ = b.enterFunction(fid);
    giveBody(&b);
    mod.restoreStub(fid, stub);
    try std.testing.expectEqual(fid, mod.firstStub(name).?);
    mod.promoteStub(fid);
    try std.testing.expect(!mod.getFunction(fid).is_extern);
    try std.testing.expect(mod.firstStub(name) == null);
}

test "a later same-name stub put back with restoreStub is upgraded after the earlier one" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const name = mod.types.internString("f");
    const first = b.declareExtern(name, &.{}, .void);
    const second = b.declareExtern(name, &.{}, .void);
    const stub = mod.getFunction(second).*;

    mod.promoteStub(second);
    _ = b.enterFunction(second);
    giveBody(&b);
    mod.restoreStub(second, stub);

    try std.testing.expectEqual(first, b.beginFunction(name, &.{}, .void));
    giveBody(&b);
    try std.testing.expectEqual(second, b.beginFunction(name, &.{}, .void));
    giveBody(&b);
}

test "a body entered inside another returns the outer cursor, and emission resumes in the outer block" {
    var mod = Module.init(std.testing.allocator);
    defer mod.deinit();
    var b = Builder.init(&mod);
    const params = [_]Function.Param{.{ .name = mod.types.internString("p"), .ty = .i64 }};
    const outer = b.beginFunction(mod.types.internString("outer"), &params, .void);
    const entry = b.appendBlock(.empty, &.{});
    b.switchToBlock(entry);
    const x = b.constInt(7, .i64);

    const inner = mod.addFunction(Function.init(mod.types.internString("inner"), &.{}, .void));
    const saved = b.enterFunction(inner);
    try std.testing.expectEqual(outer, saved.func.?);
    try std.testing.expectEqual(entry, saved.block.?);
    try std.testing.expectEqual(@as(u32, 2), saved.counter);
    b.switchToBlock(b.appendBlock(.empty, &.{}));
    const y = b.constBool(true);
    try std.testing.expectEqual(Ref.fromIndex(0), y);
    b.retVoid();

    b.restoreCursor(saved);
    const z = b.constInt(8, .i64);
    try std.testing.expectEqual(Ref.fromIndex(2), z);
    try std.testing.expectEqual(TypeId.i64, b.getRefType(x));
    try std.testing.expectEqual(@as(i64, 8), b.getRefOp(z).?.const_int);
    b.retVoid();
    b.finalize();
    try std.testing.expectEqual(@as(usize, 3), mod.getFunction(outer).blocks.items[entry.index()].insts.items.len);
    try std.testing.expectEqual(@as(usize, 2), mod.getFunction(inner).blocks.items[0].insts.items.len);
}
