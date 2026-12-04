const std = @import("std");
const types = @import("types.zig");
const inst_mod = @import("inst.zig");
const mod_mod = @import("module.zig");
const emit_mod = @import("emit_llvm.zig");
const c = @import("../llvm_api.zig").c;
const errors = @import("../errors.zig");

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;
const Module = mod_mod.Module;
const Builder = mod_mod.Builder;
const LLVMEmitter = emit_mod.LLVMEmitter;
const OptLevel = @import("../target.zig").TargetConfig.OptLevel;

fn str(module: *Module, s: []const u8) types.StringId {
    return module.types.internString(s);
}

// ── Tests ───────────────────────────────────────────────────────────────

test "emit: aggressive optimization runs LLVM's O3 pipeline" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var emitter = LLVMEmitter.init(alloc, &module, "test_o3_pipeline", .{ .opt_level = .aggressive });
    defer emitter.deinit();

    // Build optimizer_probe() { slot = 40; return slot + 2; } directly in
    // LLVM IR. The unoptimized module must contain memory traffic; O3's
    // mem2reg + constant folding must reduce it to `ret i64 42`.
    const fn_ty = c.LLVMFunctionType(emitter.cached_i64, null, 0, 0);
    const func = c.LLVMAddFunction(emitter.llvm_module, "optimizer_probe", fn_ty);
    const entry = c.LLVMAppendBasicBlockInContext(emitter.context, func, "entry");
    c.LLVMPositionBuilderAtEnd(emitter.builder, entry);
    const slot = c.LLVMBuildAlloca(emitter.builder, emitter.cached_i64, "slot");
    _ = c.LLVMBuildStore(emitter.builder, c.LLVMConstInt(emitter.cached_i64, 40, 0), slot);
    const loaded = c.LLVMBuildLoad2(emitter.builder, emitter.cached_i64, slot, "loaded");
    const sum = c.LLVMBuildAdd(emitter.builder, loaded, c.LLVMConstInt(emitter.cached_i64, 2, 0), "sum");
    _ = c.LLVMBuildRet(emitter.builder, sum);

    try emitter.verifyWithMessage();
    const before = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, before, "alloca i64") != null);

    try emitter.optimize();
    try emitter.verifyWithMessage();
    const after = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, after, "alloca i64") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "ret i64 42") != null);
}

test "emit: main() returns 42" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func main() -> i64 { return 42; }
    _ = b.beginFunction(str(&module, "main"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);
    const c42 = b.constInt(42, .i64);
    b.ret(c42, .i64);
    b.finalize();

    // Emit to LLVM
    var emitter = LLVMEmitter.init(alloc, &module, "test_ret42", .{});
    defer emitter.deinit();
    emitter.emit();

    // Verify the module is valid
    try std.testing.expect(emitter.verify());

    // Check LLVM IR contains expected patterns
    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "define") != null);
    // `main` is emitted with the C entry-point convention: it returns i32, so
    // the i64 const 42 is truncated to `ret i32 42`.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret i32 42") != null);
}

test "emit: add(a, b) returns a + b" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func add(a: i64, b: i64) -> i64 { return a + b; }
    const params = &[_]Function.Param{
        .{ .name = str(&module, "a"), .ty = .i64 },
        .{ .name = str(&module, "b"), .ty = .i64 },
    };
    _ = b.beginFunction(str(&module, "add"), params, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    // Params reach the emitter as LLVM function params, materialized by the
    // lowering pass as alloca+store. Both operands here are constants: this
    // test covers the add instruction, not the param→ref mapping.
    const a = b.constInt(10, .i64);
    const a_b = b.constInt(32, .i64);
    const sum = b.add(a, a_b, .i64);
    b.ret(sum, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_add", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "add") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret i64") != null);
}

test "emit: float arithmetic" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // Operands must be non-constant (function params) or LLVM constant-folds
    // the arithmetic away and no fadd/fmul instruction is emitted.
    _ = b.beginFunction(str(&module, "fmath"), &[_]Function.Param{
        .{ .name = str(&module, "x"), .ty = .f64 },
        .{ .name = str(&module, "y"), .ty = .f64 },
    }, .f64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const a = Ref.fromIndex(0);
    const a_b = Ref.fromIndex(1);
    const sum = b.add(a, a_b, .f64);
    const product = b.mul(sum, a_b, .f64);
    b.ret(product, .f64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_float", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "fadd") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "fmul") != null);
}

test "emit: negation" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // Negating a constant folds; negate a param so `sub 0, %x` is emitted.
    _ = b.beginFunction(str(&module, "negate"), &[_]Function.Param{
        .{ .name = str(&module, "x"), .ty = .i64 },
    }, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const val = Ref.fromIndex(0);
    const neg = b.emit(.{ .neg = .{ .operand = val } }, .i64);
    b.ret(neg, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_neg", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    // LLVM represents neg as "sub nsw i64 0, %val" or "sub i64 0, %val"
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "sub") != null);
}

test "emit: void function" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    _ = b.beginFunction(str(&module, "noop"), &.{}, .void);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);
    b.retVoid();
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_void", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret void") != null);
}

test "emit: alloca, store, load" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func f() -> i64 { var x: i64 = 10; return x; }
    _ = b.beginFunction(str(&module, "f"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const x_ptr = b.alloca(.i64); // alloca i64 → *i64
    const ten = b.constInt(10, .i64);
    b.store(x_ptr, ten); // store 10 → *x
    const loaded = b.load(x_ptr, .i64); // load *x → i64
    b.ret(loaded, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_mem", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "alloca") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "store") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "load") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret i64") != null);
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| : (i = at + needle.len) n += 1;
    return n;
}

/// Build `f()` with three loads of one slot plus a store back, either volatile
/// or plain, and return the module's LLVM text at `opt`.
fn volatileProbeIr(alloc: std.mem.Allocator, name: [:0]const u8, volatile_access: bool, opt: OptLevel) ![]const u8 {
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);
    // External linkage: an internal function with no callers is dead, and O3
    // deletes it whole — volatile body and all — before the probe can read it.
    const fid = b.beginFunction(str(&module, "f"), &.{}, .i64);
    module.getFunctionMut(fid).linkage = .external;
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const slot = b.alloca(.i64);
    b.store(slot, b.constInt(1, .i64));
    var last: Ref = undefined;
    for (0..3) |_| {
        last = if (volatile_access)
            b.emit(.{ .volatile_load = .{ .operand = slot } }, .i64)
        else
            b.load(slot, .i64);
    }
    if (volatile_access) {
        b.emitVoid(.{ .volatile_store = .{ .ptr = slot, .val = last, .val_ty = .i64 } }, .void);
    } else {
        b.store(slot, last);
    }
    b.ret(last, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, name, .{ .opt_level = opt });
    defer emitter.deinit();
    emitter.emit();
    try std.testing.expect(emitter.verify());
    try emitter.optimize();
    try emitter.verifyWithMessage();
    return alloc.dupe(u8, emitter.dumpToString());
}

test "`@volatileLoad` / `@volatileStore` carry the volatile bit and no ordering" {
    const alloc = std.testing.allocator;
    const ir_str = try volatileProbeIr(alloc, "test_volatile", true, .none);
    defer alloc.free(ir_str);

    try std.testing.expect(std.mem.indexOf(u8, ir_str, "load volatile i64") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "store volatile i64") != null);
    // Volatile is not atomic: no `load atomic` / `store atomic` form, and no
    // ordering keyword anywhere in the emitted text.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "atomic") == null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "monotonic") == null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "seq_cst") == null);
}

test "O3 keeps every volatile access and elides the plain ones" {
    const alloc = std.testing.allocator;

    const vol = try volatileProbeIr(alloc, "test_volatile_o3", true, .aggressive);
    defer alloc.free(vol);
    try std.testing.expectEqual(@as(usize, 3), countOccurrences(vol, "load volatile"));
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(vol, "store volatile"));

    // The same shape without the volatile bit is what the optimizer is free to
    // collapse — the contrast is the whole point of the flag.
    const plain = try volatileProbeIr(alloc, "test_plain_o3", false, .aggressive);
    defer alloc.free(plain);
    try std.testing.expectEqual(@as(usize, 0), countOccurrences(plain, "load "));
    try std.testing.expectEqual(@as(usize, 0), countOccurrences(plain, "store "));
}

test "volatile store uses its declared value type" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);
    _ = b.beginFunction(str(&module, "f"), &.{}, .void);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    // An i64 slot reached through a `*i32` view: the store width must follow
    // `val_ty`, not the pointee the address expression happens to carry.
    const slot = b.alloca(.i64);
    const view_ty = module.types.ptrTo(.i32);
    const view = b.emit(.{ .bitcast = .{ .operand = slot, .from = module.types.ptrTo(.i64), .to = view_ty } }, view_ty);
    b.emitVoid(.{ .volatile_store = .{ .ptr = view, .val = b.constInt(-1, .i64), .val_ty = .i64 } }, .void);
    b.retVoid();
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_volatile_width", .{ .opt_level = .none });
    defer emitter.deinit();
    emitter.emit();
    try std.testing.expect(emitter.verify());
    const ir_str = emitter.dumpToString();

    try std.testing.expect(std.mem.indexOf(u8, ir_str, "store volatile i64 -1") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "store volatile i32") == null);
}

test "emit: atomic load/store (seq_cst, aligned)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func f() -> i64 { var x: i64; atomic_store(&x, 10, seq_cst);
    //                   return atomic_load(&x, seq_cst); }
    _ = b.beginFunction(str(&module, "f"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const x_ptr = b.alloca(.i64);
    const ten = b.constInt(10, .i64);
    b.emitVoid(.{ .atomic_store = .{ .ptr = x_ptr, .val = ten, .val_ty = .i64, .ordering = .seqCst } }, .void);
    const loaded = b.emit(.{ .atomic_load = .{ .ptr = x_ptr, .ordering = .seqCst } }, .i64);
    b.ret(loaded, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_atomic", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    // Atomic load/store with seq_cst ordering AND a mandatory alignment.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "load atomic") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "store atomic") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "seq_cst") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "align 8") != null);
}

test "emit: atomic rmw (add + signed/unsigned min)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    _ = b.beginFunction(str(&module, "f"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const si = b.alloca(.i64);
    const ui = b.alloca(.u64);
    const five = b.constInt(5, .i64);
    _ = b.emit(.{ .atomic_rmw = .{ .ptr = si, .operand = five, .val_ty = .i64, .ordering = .seqCst, .kind = .add } }, .i64);
    _ = b.emit(.{ .atomic_rmw = .{ .ptr = si, .operand = five, .val_ty = .i64, .ordering = .seqCst, .kind = .min } }, .i64);
    _ = b.emit(.{ .atomic_rmw = .{ .ptr = ui, .operand = five, .val_ty = .u64, .ordering = .seqCst, .kind = .min } }, .u64);
    b.ret(five, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_rmw", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "atomicrmw add") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "atomicrmw min") != null); // signed i64
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "atomicrmw umin") != null); // unsigned u64
}

test "emit: atomic swap (xchg) + fence" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    _ = b.beginFunction(str(&module, "f"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const p = b.alloca(.i64);
    const five = b.constInt(5, .i64);
    const old = b.emit(.{ .atomic_rmw = .{ .ptr = p, .operand = five, .val_ty = .i64, .ordering = .acqRel, .kind = .xchg } }, .i64);
    b.emitVoid(.{ .atomic_fence = .{ .ordering = .seqCst } }, .void);
    b.ret(old, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_swap_fence", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "atomicrmw xchg") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "fence seq_cst") != null);
}

test "emit: atomic cmpxchg (strong + weak)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    const opt_i64 = module.types.optionalOf(.i64); // ?i64 result type

    _ = b.beginFunction(str(&module, "f"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const p = b.alloca(.i64);
    const exp = b.constInt(1, .i64);
    const des = b.constInt(2, .i64);
    // strong CAS
    _ = b.emit(.{ .atomic_cmpxchg = .{ .ptr = p, .cmp = exp, .new = des, .val_ty = .i64, .success_ordering = .acqRel, .failure_ordering = .acquire, .weak = false } }, opt_i64);
    // weak CAS
    _ = b.emit(.{ .atomic_cmpxchg = .{ .ptr = p, .cmp = exp, .new = des, .val_ty = .i64, .success_ordering = .seqCst, .failure_ordering = .seqCst, .weak = true } }, opt_i64);
    b.ret(exp, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_cas", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "cmpxchg") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "cmpxchg weak") != null); // the weak marker
}

test "emit: comparison and branch" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func f(a, b) -> i64 { if (a < b) return 1; else return 0; }
    // Params (not constants) so the icmp isn't folded.
    _ = b.beginFunction(str(&module, "cmpfn"), &[_]Function.Param{
        .{ .name = str(&module, "a"), .ty = .i64 },
        .{ .name = str(&module, "b"), .ty = .i64 },
    }, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    const then_bb = b.appendBlock(str(&module, "then"), &.{});
    const else_bb = b.appendBlock(str(&module, "else"), &.{});
    b.switchToBlock(entry);

    const a = Ref.fromIndex(0);
    const b_val = Ref.fromIndex(1);
    const cond = b.cmpLt(a, b_val);
    b.condBr(cond, then_bb, &.{}, else_bb, &.{});

    b.switchToBlock(then_bb);
    const one = b.constInt(1, .i64);
    b.ret(one, .i64);

    b.switchToBlock(else_bb);
    const zero = b.constInt(0, .i64);
    b.ret(zero, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_cmp", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "icmp") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "br i1") != null);
}

test "emit: function call" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func add(a: i64, b: i64) -> i64 { return a + b; }  (using constants)
    const add_id = b.beginFunction(str(&module, "addfn"), &[_]Function.Param{
        .{ .name = str(&module, "a"), .ty = .i64 },
        .{ .name = str(&module, "b"), .ty = .i64 },
    }, .i64);
    const add_entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(add_entry);
    const p0 = b.constInt(0, .i64); // placeholder
    const p1 = b.constInt(0, .i64);
    const sum = b.add(p0, p1, .i64);
    b.ret(sum, .i64);
    b.finalize();

    // func main() -> i64 { return addfn(3, 4); }
    _ = b.beginFunction(str(&module, "main"), &.{}, .i64);
    const main_entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(main_entry);
    const three = b.constInt(3, .i64);
    const four = b.constInt(4, .i64);
    const result = b.call(add_id, &.{ three, four }, .i64);
    b.ret(result, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_call", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "call") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "addfn") != null);
}

test "emit: widen conversion i32 to i64" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // sext of a constant folds; widen a param so `sext` is emitted.
    _ = b.beginFunction(str(&module, "wfn"), &[_]Function.Param{
        .{ .name = str(&module, "x"), .ty = .i32 },
    }, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const val = Ref.fromIndex(0);
    const wide = b.widen(val, .i32, .i64);
    b.ret(wide, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_widen", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "sext") != null);
}

test "emit: type conversion toLLVMType" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var emitter = LLVMEmitter.init(alloc, &module, "test_types", .{});
    defer emitter.deinit();

    // Just verify toLLVMType doesn't crash for all builtin types
    _ = emitter.toLLVMType(.void);
    _ = emitter.toLLVMType(.bool);
    _ = emitter.toLLVMType(.i8);
    _ = emitter.toLLVMType(.i16);
    _ = emitter.toLLVMType(.i32);
    _ = emitter.toLLVMType(.i64);
    _ = emitter.toLLVMType(.u8);
    _ = emitter.toLLVMType(.u16);
    _ = emitter.toLLVMType(.u32);
    _ = emitter.toLLVMType(.u64);
    _ = emitter.toLLVMType(.f32);
    _ = emitter.toLLVMType(.f64);
    _ = emitter.toLLVMType(.string);
    _ = emitter.toLLVMType(.any);
    _ = emitter.toLLVMType(.noreturn);
}

test "emit: a payload-carrying error channel lowers to { tag, payload } and its failable agrees" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const name = str(&module, "PayloadErr");
    const owner = module.types.internErrorOwner(&name, name);
    const bare = module.types.internMember(owner, "Bare");
    const wide = module.types.internMember(owner, "Wide");
    module.types.setMemberPayload(wide, .i64);
    const channel = module.types.errorSetType(.empty, &[_]u32{ bare, wide });
    const failable = module.types.internFailable(.i64, channel);

    var emitter = LLVMEmitter.init(alloc, &module, "test_error_payload", .{});
    defer emitter.deinit();
    const dl = c.LLVMGetModuleDataLayout(emitter.llvm_module);

    try std.testing.expectEqual(@as(u32, 12), module.types.sizeOf(channel));
    try std.testing.expectEqual(
        @as(c_ulonglong, 12),
        c.LLVMABISizeOfType(dl, emitter.toLLVMType(channel)),
    );
    try std.testing.expectEqual(
        @as(c_ulonglong, @intCast(module.types.typeSizeBytes(failable))),
        c.LLVMABISizeOfType(dl, emitter.toLLVMType(failable)),
    );
}

test "emit: a payload enum's payload area is words of its header's alignment" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const variants = [_]types.TypeInfo.EnumInfo.Variant{
        .{ .name = str(&module, "none"), .payload = .void },
        .{ .name = str(&module, "text"), .payload = .string },
        .{ .name = str(&module, "flag"), .payload = .u8 },
    };
    const word_tagged = module.types.intern(.{ .@"enum" = .{ .name = str(&module, "WordTagged"), .variants = &variants } });
    const byte_tagged = module.types.intern(.{ .@"enum" = .{ .name = str(&module, "ByteTagged"), .variants = &variants, .tag_type = .u8 } });

    var emitter = LLVMEmitter.init(alloc, &module, "test_enum_payload_words", .{});
    defer emitter.deinit();
    const dl = c.LLVMGetModuleDataLayout(emitter.llvm_module);

    const words = c.LLVMStructGetTypeAtIndex(emitter.toLLVMType(word_tagged), 1);
    try std.testing.expect(c.LLVMGetElementType(words) == emitter.cached_i64);
    try std.testing.expectEqual(@as(c_ulonglong, 2), c.LLVMGetArrayLength2(words));

    const bytes = c.LLVMStructGetTypeAtIndex(emitter.toLLVMType(byte_tagged), 1);
    try std.testing.expect(c.LLVMGetElementType(bytes) == emitter.cached_i8);
    try std.testing.expectEqual(@as(c_ulonglong, 16), c.LLVMGetArrayLength2(bytes));

    for ([_]TypeId{ word_tagged, byte_tagged }) |ty| {
        try std.testing.expectEqual(
            @as(c_ulonglong, @intCast(module.types.typeSizeBytes(ty))),
            c.LLVMABISizeOfType(dl, emitter.toLLVMType(ty)),
        );
    }
}

// ── ABI param coercion ──────────────────────────────────────────────
// Lock the C-ABI struct-coercion buckets (abiCoerceParamType / needsByval),
// which feed callconv(.c) / #extern signatures.

const llvm = @import("../llvm_api.zig");
const llvm_abi = @import("../backend/llvm/abi.zig");
const cc = llvm.c;

fn ownedFields(module: *Module, field_tys: []const TypeId) []const types.TypeInfo.StructInfo.Field {
    var fields = std.ArrayList(types.TypeInfo.StructInfo.Field).empty;
    defer fields.deinit(std.testing.allocator);
    for (field_tys, 0..) |fty, i| {
        var nb: [8]u8 = undefined;
        const fname = std.fmt.bufPrint(&nb, "f{d}", .{i}) catch unreachable;
        fields.append(std.testing.allocator, .{ .name = str(module, fname), .ty = fty }) catch unreachable;
    }
    // Dupe into the module arena so the interned type's field slice lives for
    // the module's lifetime (freed at module.deinit) — no testing-allocator leak.
    return module.slice_arena.allocator().dupe(types.TypeInfo.StructInfo.Field, fields.items) catch unreachable;
}

fn internStruct(module: *Module, name: []const u8, field_tys: []const TypeId) TypeId {
    return module.types.intern(.{ .@"struct" = .{ .name = str(module, name), .fields = ownedFields(module, field_tys) } });
}

test "emit: abiCoerceParamType coerces C-ABI structs by size bucket" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    // Intern the shapes before building the emitters (toLLVMType reads live).
    const small = internStruct(&module, "Small", &.{ .i32, .i32 }); // 8 bytes
    const mid = internStruct(&module, "Mid", &.{ .i64, .i64 }); //    16 bytes
    const big = internStruct(&module, "Big", &.{ .i64, .i64, .i64 }); // 24 bytes
    const hfa_f = internStruct(&module, "HfaF", &.{ .f32, .f32, .f32, .f32 }); // 16, all-float
    const hfa_d = internStruct(&module, "HfaD", &.{ .f64, .f64 }); // 16, all-double
    const sl = module.types.sliceOf(.i32);

    var arm = LLVMEmitter.init(alloc, &module, "test_abi_arm", .{ .triple = "aarch64-apple-darwin" });
    defer arm.deinit();
    var x86 = LLVMEmitter.init(alloc, &module, "test_abi_x86", .{ .triple = "x86_64-linux-gnu" });
    defer x86.deinit();

    // ≤ 8 bytes → i64.
    try std.testing.expect(arm.abiCoerceParamType(small, arm.toLLVMType(small)) == arm.cached_i64);
    // 9–16 bytes → [2 x i64].
    try std.testing.expect(arm.abiCoerceParamType(mid, arm.toLLVMType(mid)) == cc.LLVMArrayType2(arm.cached_i64, 2));
    // > 16 bytes → ptr (passed byval at the call/sig sites).
    try std.testing.expect(arm.abiCoerceParamType(big, arm.toLLVMType(big)) == arm.cached_ptr);
    // string / slice collapse to ptr at the C-API boundary (len dropped).
    try std.testing.expect(arm.abiCoerceParamType(.string, arm.toLLVMType(.string)) == arm.cached_ptr);
    try std.testing.expect(arm.abiCoerceParamType(sl, arm.toLLVMType(sl)) == arm.cached_ptr);
    // Scalars pass through unchanged.
    try std.testing.expect(arm.abiCoerceParamType(.i32, arm.toLLVMType(.i32)) == arm.toLLVMType(.i32));
    // AArch64 uses HFA `[k x base]`; System V AMD64 packs eightbytes into
    // `<2 x float>` / `{ <2 x float>, <2 x float> }` / `{ double, double }`.
    const vec2f = internStruct(&module, "Vec2f", &.{ .f32, .f32 });
    const dquad = internStruct(&module, "DQuad", &.{ .f64, .f64, .f64, .f64 });
    const x86_v2f = cc.LLVMVectorType(x86.cached_f32, 2);
    var x86_v4f_elems = [_]cc.LLVMTypeRef{ x86_v2f, x86_v2f };
    const x86_v4f = cc.LLVMStructTypeInContext(x86.context, &x86_v4f_elems, 2, 0);
    try std.testing.expect(x86.abiCoerceParamType(vec2f, x86.toLLVMType(vec2f)) == x86_v2f);
    try std.testing.expect(x86.abiCoerceParamType(hfa_f, x86.toLLVMType(hfa_f)) == x86_v4f);
    try std.testing.expect(x86.needsByval(dquad, x86.toLLVMType(dquad), true));
    try std.testing.expect(!arm.needsByval(dquad, arm.toLLVMType(dquad), true));
    try std.testing.expect(arm.abiCoerceParamType(hfa_f, arm.toLLVMType(hfa_f)) == cc.LLVMArrayType2(arm.cached_f32, 4));
    try std.testing.expect(arm.abiCoerceParamType(hfa_d, arm.toLLVMType(hfa_d)) == cc.LLVMArrayType2(arm.cached_f64, 2));
}

test "emit: System V AMD64 classifies unions, mixed aggregates, and register exhaustion" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const union_fi = module.types.intern(.{ .@"union" = .{ .name = str(&module, "FI"), .fields = ownedFields(&module, &.{ .f32, .i32 }) } });
    const f32x2 = module.types.arrayOf(.f32, 2);
    const union_hu = module.types.intern(.{ .@"union" = .{ .name = str(&module, "HU"), .fields = ownedFields(&module, &.{ .f32, f32x2 }) } });
    const mixed = internStruct(&module, "Mixed", &.{ .i64, .f64 });
    const three_f = internStruct(&module, "ThreeF", &.{ .f32, .f32, .f32 });
    const vec4_u8 = internStruct(&module, "Vec4U8", &.{module.types.vectorOf(.u8, 4)});
    const vec2_i32 = internStruct(&module, "Vec2I32", &.{module.types.vectorOf(.i32, 2)});
    const vec4_f32 = internStruct(&module, "Vec4F32", &.{module.types.vectorOf(.f32, 4)});

    var x86 = LLVMEmitter.init(alloc, &module, "test_sysv_abi", .{ .triple = "x86_64-linux-gnu" });
    defer x86.deinit();

    const v2f = cc.LLVMVectorType(x86.cached_f32, 2);
    const v4f = cc.LLVMVectorType(x86.cached_f32, 4);
    var mixed_elems = [_]cc.LLVMTypeRef{ x86.cached_i64, x86.cached_f64 };
    const mixed_expected = cc.LLVMStructTypeInContext(x86.context, &mixed_elems, 2, 0);
    var three_f_elems = [_]cc.LLVMTypeRef{ v2f, x86.cached_f32 };
    const three_f_expected = cc.LLVMStructTypeInContext(x86.context, &three_f_elems, 2, 0);

    try std.testing.expect(x86.abiCoerceParamType(union_fi, x86.toLLVMType(union_fi)) == x86.cached_i32);
    try std.testing.expect(x86.abiCoerceParamType(union_hu, x86.toLLVMType(union_hu)) == v2f);
    try std.testing.expect(x86.abiCoerceParamType(mixed, x86.toLLVMType(mixed)) == mixed_expected);
    try std.testing.expect(x86.abiCoerceParamType(three_f, x86.toLLVMType(three_f)) == three_f_expected);
    try std.testing.expect(x86.abiCoerceParamType(vec4_u8, x86.toLLVMType(vec4_u8)) == x86.cached_i32);
    try std.testing.expect(x86.abiCoerceParamType(vec2_i32, x86.toLLVMType(vec2_i32)) == x86.cached_f64);
    try std.testing.expect(x86.abiCoerceParamType(vec4_f32, x86.toLLVMType(vec4_f32)) == v4f);

    // Exhausting SSE registers forces a two-eightbyte SSE aggregate to pass indirectly.
    var budget = x86.abiLowering().initRegBudget(false);
    for (0..7) |_| {
        _ = x86.abiLowering().classifyParam(.f64, x86.cached_f64, true, &budget);
    }
    try std.testing.expect(x86.abiLowering().classifyParam(three_f, x86.toLLVMType(three_f), true, &budget) == .indirect);
    try std.testing.expect(x86.abiLowering().classifyParam(union_hu, x86.toLLVMType(union_hu), true, &budget) == .direct);
}

test "emit: the Microsoft x64 convention passes an aggregate of 1, 2, 4 or 8 bytes as an integer and any other by pointer" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const one = internStruct(&module, "One", &.{.u8});
    const two = internStruct(&module, "Two", &.{ .u8, .u8 });
    const three = internStruct(&module, "Three", &.{ .u8, .u8, .u8 });
    const four = internStruct(&module, "Four", &.{.f32});
    const eight = internStruct(&module, "Eight", &.{ .f32, .f32 });
    const guid = internStruct(&module, "Guid", &.{ .u32, .u16, .u16, module.types.arrayOf(.u8, 8) });

    var windows = LLVMEmitter.init(alloc, &module, "test_win64_windows", .{ .triple = "x86_64-windows-msvc" });
    defer windows.deinit();
    var kernel = LLVMEmitter.init(alloc, &module, "test_win64_kernel", .{ .triple = "x86_64-unknown-none-elf" });
    defer kernel.deinit();

    const win64 = [_]llvm_abi.AbiLowering{ windows.abiLowering(), kernel.abiLoweringFor(.win64) };
    for (win64) |abi| {
        const e = abi.e;
        try std.testing.expect(abi.abiCoerceParamType(one, e.toLLVMType(one)) == e.cached_i8);
        try std.testing.expect(abi.abiCoerceParamType(two, e.toLLVMType(two)) == e.cached_i16);
        try std.testing.expect(abi.needsByval(three, e.toLLVMType(three), true));
        try std.testing.expect(abi.abiCoerceParamType(four, e.toLLVMType(four)) == e.cached_i32);
        try std.testing.expect(abi.abiCoerceParamType(eight, e.toLLVMType(eight)) == e.cached_i64);
        try std.testing.expect(abi.needsByval(guid, e.toLLVMType(guid), true));
        try std.testing.expect(!abi.usesLlvmByvalAttr());
    }

    // The C convention of the kernel is System V.
    var sysv_elems = [_]cc.LLVMTypeRef{ kernel.cached_i64, kernel.cached_i64 };
    const sysv_guid = cc.LLVMStructTypeInContext(kernel.context, &sysv_elems, 2, 0);
    try std.testing.expect(kernel.abiLoweringFor(.c).abiCoerceParamType(guid, kernel.toLLVMType(guid)) == sysv_guid);
}

// Default ABI must pack ≤8-byte non-HFA structs (Color-shaped
// `{i8×4}`) into i64 so AArch64 does not expand them into four i8 args that
// mis-spill. string / HFA / mid / large stay raw.
test "emit: abiCoerceDefaultParamType packs only small non-HFA structs" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const color = internStruct(&module, "Color", &.{ .u8, .u8, .u8, .u8 }); // 4 bytes
    const pair = internStruct(&module, "Pair", &.{ .i32, .i32 }); // 8 bytes
    const mid = internStruct(&module, "Mid", &.{ .i64, .i64 }); // 16 bytes
    const big = internStruct(&module, "Big", &.{ .i64, .i64, .i64 }); // 24 bytes
    const hfa_f = internStruct(&module, "HfaF", &.{ .f32, .f32 }); // HFA
    const sl = module.types.sliceOf(.i32);

    var emitter = LLVMEmitter.init(alloc, &module, "test_default_abi", .{});
    defer emitter.deinit();

    try std.testing.expect(emitter.abiCoerceDefaultParamType(color, emitter.toLLVMType(color)) == emitter.cached_i64);
    try std.testing.expect(emitter.abiCoerceDefaultParamType(pair, emitter.toLLVMType(pair)) == emitter.cached_i64);
    // Mid / big / HFA / string / slice unchanged on the default path.
    try std.testing.expect(emitter.abiCoerceDefaultParamType(mid, emitter.toLLVMType(mid)) == emitter.toLLVMType(mid));
    try std.testing.expect(emitter.abiCoerceDefaultParamType(big, emitter.toLLVMType(big)) == emitter.toLLVMType(big));
    try std.testing.expect(emitter.abiCoerceDefaultParamType(hfa_f, emitter.toLLVMType(hfa_f)) == emitter.toLLVMType(hfa_f));
    try std.testing.expect(emitter.abiCoerceDefaultParamType(.string, emitter.toLLVMType(.string)) == emitter.toLLVMType(.string));
    try std.testing.expect(emitter.abiCoerceDefaultParamType(sl, emitter.toLLVMType(sl)) == emitter.toLLVMType(sl));
    try std.testing.expect(emitter.abiCoerceDefaultParamType(.i32, emitter.toLLVMType(.i32)) == emitter.toLLVMType(.i32));
}

test "emit: needsByval only for > 16-byte non-HFA structs" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const small = internStruct(&module, "Small", &.{ .i32, .i32 });
    const mid = internStruct(&module, "Mid", &.{ .i64, .i64 });
    const big = internStruct(&module, "Big", &.{ .i64, .i64, .i64 });
    const hfa_d = internStruct(&module, "HfaD", &.{ .f64, .f64 });
    const sl = module.types.sliceOf(.i32);

    var emitter = LLVMEmitter.init(alloc, &module, "test_byval", .{});
    defer emitter.deinit();

    try std.testing.expect(emitter.needsByval(big, emitter.toLLVMType(big), true)); // > 16
    try std.testing.expect(!emitter.needsByval(small, emitter.toLLVMType(small), true));
    try std.testing.expect(!emitter.needsByval(mid, emitter.toLLVMType(mid), true)); // exactly 16
    try std.testing.expect(!emitter.needsByval(hfa_d, emitter.toLLVMType(hfa_d), true)); // HFA
    try std.testing.expect(!emitter.needsByval(.string, emitter.toLLVMType(.string), true));
    try std.testing.expect(!emitter.needsByval(sl, emitter.toLLVMType(sl), true));
    try std.testing.expect(!emitter.needsByval(.i32, emitter.toLLVMType(.i32), true)); // non-struct
}

// A C `va_list` parameter is one pointer-shaped word on every supported target,
// whatever the cursor's own storage measures.
test "emit: a C-variadic cursor parameter is a plain pointer at every width" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const one_word = internStruct(&module, "@VaList", &.{.usize});
    const sysv = internStruct(&module, "@VaList", &.{ .usize, .usize, .usize });
    const aapcs = internStruct(&module, "@VaList", &.{ .usize, .usize, .usize, .usize });

    var emitter = LLVMEmitter.init(alloc, &module, "test_valist_abi", .{});
    defer emitter.deinit();

    for ([_]TypeId{ one_word, sysv, aapcs }) |cursor| {
        try std.testing.expect(emitter.abiCoerceParamType(cursor, emitter.toLLVMType(cursor)) == emitter.cached_ptr);
        try std.testing.expect(!emitter.needsByval(cursor, emitter.toLLVMType(cursor), true));
    }
}

// ── Struct/Enum/Union tests ─────────────────────────────────────────

test "emit: struct_init and struct_get" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    // Create a struct type: Point { x: i64, y: i64 }
    const fields = &[_]types.TypeInfo.StructInfo.Field{
        .{ .name = str(&module, "x"), .ty = .i64 },
        .{ .name = str(&module, "y"), .ty = .i64 },
    };
    const owned_fields = alloc.dupe(types.TypeInfo.StructInfo.Field, fields) catch unreachable;
    defer alloc.free(owned_fields);
    const point_ty = module.types.intern(.{ .@"struct" = .{
        .name = str(&module, "Point"),
        .fields = owned_fields,
    } });

    var b = Builder.init(&module);

    // func f(v) -> i64 { p = Point{v, 20}; return p.y; }
    // A param operand keeps the aggregate non-constant so insertvalue /
    // extractvalue survive (a fully-constant struct would be folded).
    _ = b.beginFunction(str(&module, "f"), &[_]Function.Param{
        .{ .name = str(&module, "v"), .ty = .i64 },
    }, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const x = Ref.fromIndex(0);
    const y = b.constInt(20, .i64);
    const p = b.structInit(&.{ x, y }, point_ty);
    const py = b.structGet(p, 1, .i64);
    b.ret(py, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_struct", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "insertvalue") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "extractvalue") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret i64") != null);
}

test "emit: struct_gep (pointer to field)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    // Create struct type
    const fields = &[_]types.TypeInfo.StructInfo.Field{
        .{ .name = str(&module, "x"), .ty = .i64 },
        .{ .name = str(&module, "y"), .ty = .i64 },
    };
    const owned_fields = alloc.dupe(types.TypeInfo.StructInfo.Field, fields) catch unreachable;
    defer alloc.free(owned_fields);
    const point_ty = module.types.intern(.{ .@"struct" = .{
        .name = str(&module, "Point"),
        .fields = owned_fields,
    } });
    const ptr_i64 = module.types.ptrTo(.i64);

    var b = Builder.init(&module);

    // func f() -> i64 { var p: Point; p.y = 42; return p.y; }
    _ = b.beginFunction(str(&module, "gepfn"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const p_ptr = b.alloca(point_ty);
    const y_ptr = b.structGepTyped(p_ptr, 1, ptr_i64, point_ty);
    const c42 = b.constInt(42, .i64);
    b.store(y_ptr, c42);
    const loaded = b.load(y_ptr, .i64);
    b.ret(loaded, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_gep", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "getelementptr") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "store") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret i64") != null);
}

test "emit: struct_gep with unrecoverable aggregate metadata fails loudly" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);
    _ = b.beginFunction(str(&module, "invalid_struct_gep"), &.{}, .void);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    // A scalar alloca is pointer-shaped at LLVM level, but neither its IR nor
    // LLVM producer metadata names an aggregate. It must not become i64 GEP IR.
    const scalar_ptr = b.alloca(.i64);
    _ = b.structGep(scalar_ptr, 0, module.types.ptrTo(.i64));
    b.retVoid();
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_invalid_struct_gep", .{});
    defer emitter.deinit();
    emitter.print_emission_diagnostics = false;
    emitter.emit();

    try std.testing.expect(emitter.emission_failed);
    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "getelementptr i64") == null);
}

test "emit: union_gep with unrecoverable aggregate metadata fails loudly" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);
    _ = b.beginFunction(str(&module, "invalid_union_gep"), &.{}, .void);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const scalar_ptr = b.alloca(.i64);
    _ = b.emit(.{ .union_gep = .{ .base = scalar_ptr, .field_index = 0 } }, module.types.ptrTo(.i64));
    b.retVoid();
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_invalid_union_gep", .{});
    defer emitter.deinit();
    emitter.print_emission_diagnostics = false;
    emitter.emit();

    try std.testing.expect(emitter.emission_failed);
    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "getelementptr i64") == null);
}

test "emit: enum_init and enum_tag (plain enum)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    // Create a plain enum type: Color { Red, Green, Blue }
    const variants = &[_]types.TypeInfo.EnumInfo.Variant{
        .{ .name = str(&module, "Red") },
        .{ .name = str(&module, "Green") },
        .{ .name = str(&module, "Blue") },
    };
    const owned_variants = alloc.dupe(types.TypeInfo.EnumInfo.Variant, variants) catch unreachable;
    defer alloc.free(owned_variants);
    const color_ty = module.types.intern(.{ .@"enum" = .{
        .name = str(&module, "Color"),
        .variants = owned_variants,
    } });

    var b = Builder.init(&module);

    // func f() -> i64 { c = Color.Green; return tag(c); }
    _ = b.beginFunction(str(&module, "enumfn"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const green = b.enumInit(1, Ref.none, color_ty); // Green = tag 1
    const tag = b.enumTag(green, .i32);
    // Widen tag from i32 to i64 for the return
    const wide = b.widen(tag, .i32, .i64);
    b.ret(wide, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_enum", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    // Plain enum is just an integer constant
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret i64") != null);
}

test "emit: payload enum (enum_init with payload, enum_tag, enum_payload)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    // Shape { Circle: f64, Rect: i64 }
    const ufields = &[_]types.TypeInfo.EnumInfo.Variant{
        .{ .name = str(&module, "Circle"), .payload = .f64 },
        .{ .name = str(&module, "Rect"), .payload = .i64 },
    };
    const owned_ufields = alloc.dupe(types.TypeInfo.EnumInfo.Variant, ufields) catch unreachable;
    defer alloc.free(owned_ufields);
    const shape_ty = module.types.intern(.{ .@"enum" = .{
        .name = str(&module, "Shape"),
        .variants = owned_ufields,
    } });

    var b = Builder.init(&module);

    // func f(r) -> f64 { s = Shape.Circle(r); ...; return payload; }
    // Param payload keeps the union value non-constant (else folded).
    _ = b.beginFunction(str(&module, "unionfn"), &[_]Function.Param{
        .{ .name = str(&module, "r"), .ty = .f64 },
    }, .f64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const radius = Ref.fromIndex(0);
    const shape = b.enumInit(0, radius, shape_ty); // Circle = tag 0
    const tag = b.emit(.{ .enum_tag = .{ .operand = shape } }, .i64);
    _ = tag; // tag is used but we just check it doesn't crash
    const payload = b.emit(.{ .enum_payload = .{ .base = shape, .field_index = 0 } }, .f64);
    b.ret(payload, .f64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_union", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    // A payload enum's enum_init/enum_payload lower to a memory pattern
    // (alloca + GEP + store/load), not SSA insert/extractvalue. enum_tag
    // does emit extractvalue.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "alloca") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "getelementptr") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "extractvalue") != null);
}

test "emit: union_get (reinterpret union field)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    // Union: Data { as_int: i64, as_float: f64 }
    const ufields = &[_]types.TypeInfo.StructInfo.Field{
        .{ .name = str(&module, "as_int"), .ty = .i64 },
        .{ .name = str(&module, "as_float"), .ty = .f64 },
    };
    const owned_ufields = alloc.dupe(types.TypeInfo.StructInfo.Field, ufields) catch unreachable;
    defer alloc.free(owned_ufields);
    const data_ty = module.types.intern(.{ .@"union" = .{
        .name = str(&module, "Data"),
        .fields = owned_ufields,
    } });

    var b = Builder.init(&module);

    // func f() -> i64 { d : Data = .{ as_int = 42 }; return d.as_int; }
    _ = b.beginFunction(str(&module, "ugfn"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const slot = b.alloca(data_ty);
    const as_int = b.emit(.{ .union_gep = .{ .base = slot, .field_index = 0, .base_type = data_ty } }, module.types.ptrTo(.i64));
    b.store(as_int, b.constInt(42, .i64));
    const d = b.load(slot, data_ty);
    const got = b.emit(.{ .union_get = .{ .base = d, .field_index = 0 } }, .i64);
    b.ret(got, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_union_get", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    // Should contain alloca + store + load pattern
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "alloca") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "load") != null);
}

test "emit: a union whose storage member leaves bytes out leads with an integer or byte vector of its alignment" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const padded = internStruct(&module, "Padded", &.{ .u8, .i32 });
    const v3 = module.types.vectorOf(.f32, 3);
    const by_padded = module.types.intern(.{ .@"union" = .{
        .name = str(&module, "ByPadded"),
        .fields = ownedFields(&module, &.{ padded, module.types.arrayOf(.u8, 8) }),
    } });
    const by_v3 = module.types.intern(.{ .@"union" = .{
        .name = str(&module, "ByV3"),
        .fields = ownedFields(&module, &.{ v3, module.types.arrayOf(.u8, 16) }),
    } });

    var emitter = LLVMEmitter.init(alloc, &module, "test_union_head", .{});
    defer emitter.deinit();

    var int_head = [_]c.LLVMTypeRef{ emitter.cached_i32, c.LLVMArrayType2(emitter.cached_i8, 4) };
    try std.testing.expect(emitter.toLLVMType(by_padded) == c.LLVMStructTypeInContext(emitter.context, &int_head, 2, 0));
    var vector_head = [_]c.LLVMTypeRef{c.LLVMVectorType(emitter.cached_i8, 16)};
    try std.testing.expect(emitter.toLLVMType(by_v3) == c.LLVMStructTypeInContext(emitter.context, &vector_head, 1, 0));
}

// ── Array/Slice tests ───────────────────────────────────────────────

test "emit: array index_get" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const arr_ty = module.types.arrayOf(.i64, 3);

    var b = Builder.init(&module);

    // func f() -> i64 { arr: [3]i64 = ---; return arr[1]; }
    _ = b.beginFunction(str(&module, "arr_idx"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const undef_arr = b.emit(.{ .const_undef = {} }, arr_ty);
    const idx = b.constInt(1, .i64);
    const elem = b.emit(.{ .index_get = .{ .lhs = undef_arr, .rhs = idx } }, .i64);
    b.ret(elem, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_arr_idx", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "getelementptr") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret i64") != null);
}

test "emit: length on slice" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func f(s: string) -> i64 { return s.len; }
    // A string param keeps the value non-constant so extractvalue survives.
    _ = b.beginFunction(str(&module, "strlen"), &[_]Function.Param{
        .{ .name = str(&module, "s"), .ty = .string },
    }, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const s = Ref.fromIndex(0);
    const len = b.emit(.{ .length = .{ .operand = s } }, .i64);
    b.ret(len, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_len", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "extractvalue") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret i64") != null);
}

test "emit: data_ptr on slice" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const ptr_ty = module.types.ptrTo(.u8);

    var b = Builder.init(&module);

    // func f(s: string) -> *u8 { return s.ptr; }
    // Param string → extractvalue survives (a constant string would fold).
    _ = b.beginFunction(str(&module, "dptr"), &[_]Function.Param{
        .{ .name = str(&module, "s"), .ty = .string },
    }, ptr_ty);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const s = Ref.fromIndex(0);
    const ptr = b.emit(.{ .data_ptr = .{ .operand = s } }, ptr_ty);
    b.ret(ptr, ptr_ty);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_dptr", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "extractvalue") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret ptr") != null);
}

test "emit: array_to_slice" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const arr_ty = module.types.arrayOf(.i64, 4);
    const slice_ty = module.types.sliceOf(.i64);

    var b = Builder.init(&module);

    // func f() -> []i64 { var arr: [4]i64 = ---; return arr[:]; }
    _ = b.beginFunction(str(&module, "a2s"), &.{}, slice_ty);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const undef_arr = b.emit(.{ .const_undef = {} }, arr_ty);
    const slice = b.emit(.{ .array_to_slice = .{ .operand = undef_arr } }, slice_ty);
    b.ret(slice, slice_ty);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_a2s", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    // Should have GEP for array decay + insertvalue for slice construction
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "getelementptr") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "insertvalue") != null);
}

test "emit: subslice" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const slice_ty = module.types.sliceOf(.u8);

    var b = Builder.init(&module);

    // func f(s: []u8, lo: i64, hi: i64) -> []u8 { return s[lo..hi]; }
    // All operands are params: a constant base folds the GEP, and constant
    // lo/hi fold the `hi - lo` subtraction.
    _ = b.beginFunction(str(&module, "ssfn"), &[_]Function.Param{
        .{ .name = str(&module, "s"), .ty = slice_ty },
        .{ .name = str(&module, "lo"), .ty = .i64 },
        .{ .name = str(&module, "hi"), .ty = .i64 },
    }, slice_ty);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const s = Ref.fromIndex(0);
    const lo = Ref.fromIndex(1);
    const hi = Ref.fromIndex(2);
    const sub = b.emit(.{ .subslice = .{ .base = s, .lo = lo, .hi = hi } }, slice_ty);
    b.ret(sub, slice_ty);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_subslice", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    // Should have GEP for ptr+lo and sub for hi-lo
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "getelementptr") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "sub") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "insertvalue") != null);
}

// ── Optional tests ──────────────────────────────────────────────────

test "emit: optional_wrap and optional_unwrap (value type)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const opt_ty = module.types.optionalOf(.i64);

    var b = Builder.init(&module);

    // func f(v) -> i64 { opt = wrap(v); return unwrap(opt); }
    // Param value keeps the optional non-constant (else insertvalue folds).
    _ = b.beginFunction(str(&module, "optfn"), &[_]Function.Param{
        .{ .name = str(&module, "v"), .ty = .i64 },
    }, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const val = Ref.fromIndex(0);
    const wrapped = b.optionalWrap(val, opt_ty);
    const unwrapped = b.optionalUnwrap(wrapped, .i64);
    b.ret(unwrapped, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_opt", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    // wrap = insertvalue, unwrap = extractvalue
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "insertvalue") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "extractvalue") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret i64") != null);
}

test "emit: optional_has_value" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const opt_ty = module.types.optionalOf(.i64);

    var b = Builder.init(&module);

    // Param value keeps the optional non-constant (else extractvalue folds).
    _ = b.beginFunction(str(&module, "hasfn"), &[_]Function.Param{
        .{ .name = str(&module, "v"), .ty = .i64 },
    }, .bool);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const val = Ref.fromIndex(0);
    const wrapped = b.optionalWrap(val, opt_ty);
    const has = b.optionalHasValue(wrapped);
    b.ret(has, .bool);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_has", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "extractvalue") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "ret i1") != null);
}

// ── Switch branch test ──────────────────────────────────────────────

test "emit: switch_br" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func f(x: i64) -> i64 { match x { 0 => 10, 1 => 20, _ => 30 } }
    _ = b.beginFunction(str(&module, "swfn"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    const case0 = b.appendBlock(str(&module, "case0"), &.{});
    const case1 = b.appendBlock(str(&module, "case1"), &.{});
    const default_bb = b.appendBlock(str(&module, "default"), &.{});
    b.switchToBlock(entry);

    const x = b.constInt(1, .i64);
    const cases = alloc.dupe(inst_mod.SwitchBranch.Case, &.{
        .{ .value = 0, .target = case0, .args = &.{} },
        .{ .value = 1, .target = case1, .args = &.{} },
    }) catch unreachable;
    defer alloc.free(cases);
    b.emitVoid(.{ .switch_br = .{
        .operand = x,
        .cases = cases,
        .default = default_bb,
        .default_args = &.{},
    } }, .void);

    b.switchToBlock(case0);
    b.ret(b.constInt(10, .i64), .i64);

    b.switchToBlock(case1);
    b.ret(b.constInt(20, .i64), .i64);

    b.switchToBlock(default_bb);
    b.ret(b.constInt(30, .i64), .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_switch", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "switch") != null);
}

// ── Closure test ────────────────────────────────────────────────────

test "emit: closure_create" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const closure_ty = module.types.closureType(&.{.i64}, .i64);

    var b = Builder.init(&module);

    // Create a dummy trampoline function
    const tramp_id = b.beginFunction(str(&module, "tramp"), &[_]inst_mod.Function.Param{
        .{ .name = str(&module, "env"), .ty = .i64 },
        .{ .name = str(&module, "x"), .ty = .i64 },
    }, .i64);
    const tramp_entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(tramp_entry);
    b.ret(b.constInt(0, .i64), .i64);
    b.finalize();

    // func f(e: *void) -> closure { return closure_create(tramp, e); }
    // A non-constant env keeps the {fnPtr, env} aggregate non-constant so
    // the insertvalue isn't folded (a null env + constant fnPtr would fold).
    const env_ty = module.types.ptrTo(.void);
    _ = b.beginFunction(str(&module, "mkclose"), &[_]inst_mod.Function.Param{
        .{ .name = str(&module, "e"), .ty = env_ty },
    }, closure_ty);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const cl = b.emit(.{ .closure_create = .{ .func = tramp_id, .env = Ref.fromIndex(0) } }, closure_ty);
    b.ret(cl, closure_ty);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_closure", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "insertvalue") != null);
}

// ── Box/Unbox Any test ──────────────────────────────────────────────

test "emit: box_any and unbox_any" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func f(v) -> i64 { slot = alloca; *slot = v; a = box(slot); return unbox(a); }
    // box_any takes the value's ADDRESS (the borrow representation); unbox_any
    // loads back through the view. Param value keeps the box non-constant.
    _ = b.beginFunction(str(&module, "anyfn"), &[_]Function.Param{
        .{ .name = str(&module, "v"), .ty = .i64 },
    }, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    const val = Ref.fromIndex(0);
    const slot = b.alloca(.i64);
    b.store(slot, val);
    const boxed = b.emit(.{ .box_any = .{ .operand = slot, .source_type = .i64 } }, .any);
    const unboxed = b.emit(.{ .unbox_any = .{ .operand = boxed } }, .i64);
    b.ret(unboxed, .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_any", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "insertvalue") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "extractvalue") != null);
}

test "emit: DWARF debug info (compile unit + subprogram + per-inst location)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func main() -> i64 { return 42; } — with the `return` instruction
    // carrying a span that lands on line 3 of the source map below.
    _ = b.beginFunction(str(&module, "main"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);
    // "a\nb\nXYZ" — byte offset 4 ('X') is line 3, col 1.
    b.current_span = .{ .start = 4, .end = 5 };
    const c42 = b.constInt(42, .i64);
    b.ret(c42, .i64);
    b.finalize();

    // Source map keyed on the main file. setDebugContext + opt none
    // turns DWARF emission on (release opt levels skip it entirely).
    var sources = std.StringHashMap([:0]const u8).init(alloc);
    defer sources.deinit();
    try sources.put("probe.sx", "a\nb\nXYZ");
    var lines: errors.LineIndex = .{ .allocator = alloc };
    defer lines.deinit();

    var emitter = LLVMEmitter.init(alloc, &module, "test_dwarf", .{ .opt_level = .none });
    defer emitter.deinit();
    emitter.setDebugContext(&sources, &lines, "probe.sx");
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    // Module flags, compile unit on the main file, a subprogram for main,
    // and the return instruction's location resolved to line 3.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "\"Debug Info Version\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "\"Dwarf Version\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "DICompileUnit") != null);
    // A bare filename (no directory component) must
    // still get a NON-EMPTY `directory:` — an empty `DW_AT_comp_dir` makes ld
    // silently drop the whole debug map, so the binary becomes undebuggable.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "DIFile(filename: \"probe.sx\", directory: \".\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "DISubprogram(name: \"main\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "DILocation(line: 3") != null);
}

test "emit: no DWARF without a debug context (unit-test default)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);
    _ = b.beginFunction(str(&module, "main"), &.{}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);
    b.ret(b.constInt(42, .i64), .i64);
    b.finalize();

    // No setDebugContext call → no source map → debug info off even at
    // opt none. Confirms the gate keeps the metadata out by default.
    var emitter = LLVMEmitter.init(alloc, &module, "test_no_dwarf", .{ .opt_level = .none });
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());
    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "DICompileUnit") == null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "!dbg") == null);
}

// ── FFI arg-type lookup must fail loudly, never silently `.void` ──
// `argIRTypeOrFail` backs the call-arg lowering of objc_msgSend and of
// inline-asm inputs. A ref it cannot resolve is
// a codegen invariant violation; it must surface the dedicated `.unresolved`
// tripwire sentinel (which `toLLVMType` hard-panics on) rather than a silent
// `.void` default, which would emit a void-typed extern-call argument.
test "emit: argIRTypeOrFail surfaces .unresolved for an unresolvable FFI arg ref" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func ffifn(a: i64, b: f64) -> void { <entry> }
    const fid = b.beginFunction(str(&module, "ffifn"), &[_]Function.Param{
        .{ .name = str(&module, "a"), .ty = .i64 },
        .{ .name = str(&module, "b"), .ty = .f64 },
    }, .void);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);
    b.retVoid();
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_ffi_argty", .{});
    defer emitter.deinit();
    emitter.current_func_idx = fid.index();

    // Happy path: a real arg ref (param 0 / param 1) resolves to its declared
    // IR type.
    try std.testing.expectEqual(TypeId.i64, emitter.argIRTypeOrFail(Ref.fromIndex(0)));
    try std.testing.expectEqual(TypeId.f64, emitter.argIRTypeOrFail(Ref.fromIndex(1)));

    // A ref past every param and instruction is unresolvable.
    const bogus = Ref.fromIndex(100_000);
    try std.testing.expectEqual(@as(?TypeId, null), emitter.getRefIRType(bogus));

    // A `getRefIRType(arg) orelse .void` default silently yields `.void` here —
    // a real, load-bearing type that downstream ABI coercion treats as a
    // legitimate (void-typed) extern argument.
    try std.testing.expectEqual(TypeId.void, emitter.getRefIRType(bogus) orelse TypeId.void);

    // The helper returns the dedicated `.unresolved` sentinel, never `.void`,
    // so the failure cannot masquerade as a real type.
    try std.testing.expectEqual(TypeId.unresolved, emitter.argIRTypeOrFail(bogus));
    try std.testing.expect(emitter.argIRTypeOrFail(bogus) != .void);
}

// ── reflection-builtin arg-type lookup must fail loudly, never `.i64` ──
// `reflectArgRepr` backs the `type_name` / `rt_type_eq` reflection builtins, which read
// their `Type` arg as a boxed `Any` aggregate (`.any` → extract value field) or a bare
// i64 TypeId index. A ref it cannot resolve is a codegen invariant violation; it must
// surface `.unresolved` (which the emit site hard-panics on) instead of a silent
// `.i64` default that would mis-classify a boxed arg as bare and read the wrong
// value with no diagnostic.
test "emit: reflectArgRepr surfaces .unresolved for an unresolvable reflection arg ref" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func reflfn(boxed: any, bare: i64) -> void { <entry> }
    const fid = b.beginFunction(str(&module, "reflfn"), &[_]Function.Param{
        .{ .name = str(&module, "boxed"), .ty = .any },
        .{ .name = str(&module, "bare"), .ty = .i64 },
    }, .void);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);
    b.retVoid();
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_refl_argty", .{});
    defer emitter.deinit();
    emitter.current_func_idx = fid.index();

    // Happy path: a boxed `.any` Type arg classifies as `.boxed` (extract value
    // field); a bare `.i64` TypeId arg classifies as `.bare` (use directly).
    try std.testing.expectEqual(LLVMEmitter.ReflectArgRepr.boxed, emitter.reflectArgRepr(Ref.fromIndex(0)));
    try std.testing.expectEqual(LLVMEmitter.ReflectArgRepr.bare, emitter.reflectArgRepr(Ref.fromIndex(1)));

    // A ref past every param and instruction is unresolvable.
    const bogus = Ref.fromIndex(100_000);
    try std.testing.expectEqual(@as(?TypeId, null), emitter.getRefIRType(bogus));

    // A `getRefIRType(arg) orelse .i64` default silently yields `.i64` here —
    // which `!= .any`, so the reflection arm would treat a failed lookup as a
    // bare i64 and read the wrong value with no diagnostic.
    try std.testing.expectEqual(TypeId.i64, emitter.getRefIRType(bogus) orelse TypeId.i64);
    try std.testing.expect((emitter.getRefIRType(bogus) orelse TypeId.i64) != .any);

    // The classifier returns the dedicated `.unresolved` variant,
    // never `.bare`, so the emit site trips its hard panic instead of silently
    // reading the wrong value.
    try std.testing.expectEqual(LLVMEmitter.ReflectArgRepr.unresolved, emitter.reflectArgRepr(bogus));
    try std.testing.expect(emitter.reflectArgRepr(bogus) != .bare);
}

test "emit: @abi(.naked) function gets the naked attribute (no frame-pointer)" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);

    // func answer() -> i64 @abi(.naked) { asm volatile { "ret" }; unreachable }
    // The naked attribute is keyed off Function.is_naked in the declaration pass,
    // independent of the body — a minimal asm + unreachable body suffices.
    _ = b.beginFunction(str(&module, "answer"), &.{}, .i64);
    b.currentFunc().is_naked = true;
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);

    b.emitVoid(.{ .inline_asm = .{
        .template = str(&module, "ret"),
        .operands = &.{},
        .clobbers = &.{},
        .has_side_effects = true,
    } }, .void);
    b.emitUnreachable();
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_pure", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    const ir_str = emitter.dumpToString();
    // The naked attribute is present; a naked function carries no frame-pointer
    // attribute (incompatible with a frameless function).
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "naked") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "frame-pointer") == null);
}

test "a strided kind's member tables cost its member ROW, not its length" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    const length = 1 << 20;
    _ = module.types.arrayOf(.u8, length);

    var b = Builder.init(&module);

    // func member(v: any, i: i64) -> i64 { rt_field_offset(v, i) + rt_member_type(v, i) }
    _ = b.beginFunction(str(&module, "member"), &[_]Function.Param{
        .{ .name = str(&module, "v"), .ty = .any },
        .{ .name = str(&module, "i"), .ty = .i64 },
    }, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);
    const args = [_]Ref{ Ref.fromIndex(0), Ref.fromIndex(1) };
    const offset = b.callBuiltin(.rt_field_offset, &args, .i64);
    const member = b.callBuiltin(.rt_member_type, &args, .i64);
    b.ret(b.add(offset, member, .i64), .i64);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_member_tables", .{});
    defer emitter.deinit();
    emitter.emit();

    try std.testing.expect(emitter.verify());

    var g = c.LLVMGetFirstGlobal(emitter.llvm_module);
    while (g != null) : (g = c.LLVMGetNextGlobal(g)) {
        const initializer = c.LLVMGetInitializer(g);
        if (initializer == null) continue;
        const ty = c.LLVMTypeOf(initializer);
        if (c.LLVMGetTypeKind(ty) != c.LLVMArrayTypeKind) continue;
        try std.testing.expect(c.LLVMGetArrayLength(ty) < length);
    }
}

test "integer predicates expand late types into reachable exact-width reads" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();
    var b = Builder.init(&module);
    _ = b.beginFunction(str(&module, "integer_read"), &.{.{ .name = str(&module, "view"), .ty = .any }}, .i64);
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    const exact = b.appendBlock(str(&module, "exact"), &.{});
    const integer = b.appendBlock(str(&module, "integer"), &.{});
    const refuse = b.appendBlock(str(&module, "refuse"), &.{});
    b.switchToBlock(entry);
    const av = Ref.fromIndex(0);
    const tag = b.structGet(av, 1, .type_value);
    b.categorySwitchBr(tag, &.{.{ .value = TypeId.i32.index(), .target = exact, .args = &.{} }}, &.{.{ .category = .int, .target = integer }}, refuse);
    b.switchToBlock(exact);
    b.ret(b.constInt(71, .i64), .i64);
    b.switchToBlock(integer);
    b.ret(b.callBuiltin(.read_integer, &.{av}, .i64), .i64);
    b.switchToBlock(refuse);
    b.emitUnreachable();
    b.finalize();
    const late = module.types.internInteger(40, true);
    _ = module.types.internInteger(40, false);
    var emitter = LLVMEmitter.init(alloc, &module, "integer_predicates", .{});
    defer emitter.deinit();
    emitter.emit();
    try std.testing.expect(emitter.verify());
    const text = emitter.dumpToString();
    const edge = try std.fmt.allocPrint(alloc, "i64 {d}, label %integer", .{late.index()});
    defer alloc.free(edge);
    try std.testing.expect(std.mem.indexOf(u8, text, edge) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "i64 4, label %exact") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "i64 4, label %integer") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "trunc i64 %word to i40") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "sext i40") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zext i40") != null);
}

fn cpuFeatureIndex(arch: @import("../cpu_features.zig").Arch, name: []const u8) u16 {
    const cpu_features = @import("../cpu_features.zig");
    for (cpu_features.features, 0..) |f, i| {
        if (f.arch == arch and std.mem.eql(u8, f.llvm_name, name)) return @intCast(i);
    }
    unreachable;
}

test "a @cpu.enable function carries the target's features and then each of its own" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);
    const fid = b.beginFunction(str(&module, "fold"), &.{}, .void);
    const features = [_]u16{ cpuFeatureIndex(.x86, "pclmul"), cpuFeatureIndex(.x86, "sse4.1") };
    module.getFunctionMut(fid).cpu_features = &features;
    const entry = b.appendBlock(str(&module, "entry"), &.{});
    b.switchToBlock(entry);
    b.retVoid();
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_target_features", .{ .triple = "x86_64-linux-gnu", .features = "+avx" });
    defer emitter.deinit();
    emitter.emit();
    try std.testing.expect(emitter.verify());
    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "\"target-features\"=\"+avx,+pclmul,+sse4.1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "\"target-cpu\"") == null);

    var plain = Module.init(alloc);
    defer plain.deinit();
    var pb = Builder.init(&plain);
    const pfid = pb.beginFunction(str(&plain, "fold"), &.{}, .void);
    plain.getFunctionMut(pfid).cpu_features = &features;
    pb.switchToBlock(pb.appendBlock(str(&plain, "entry"), &.{}));
    pb.retVoid();
    pb.finalize();
    var plain_emitter = LLVMEmitter.init(alloc, &plain, "test_target_features_plain", .{ .triple = "x86_64-linux-gnu" });
    defer plain_emitter.deinit();
    plain_emitter.emit();
    try std.testing.expect(std.mem.indexOf(u8, plain_emitter.dumpToString(), "\"target-features\"=\"+pclmul,+sse4.1\"") != null);
}

test "@cpu.has folds a baseline feature to true and a feature of another architecture to false" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();

    var b = Builder.init(&module);
    _ = b.beginFunction(str(&module, "probe"), &.{}, .bool);
    b.switchToBlock(b.appendBlock(str(&module, "entry"), &.{}));
    const sse2 = [_]u16{cpuFeatureIndex(.x86, "sse2")};
    const crc = [_]u16{cpuFeatureIndex(.aarch64, "crc")};
    const pclmul = [_]u16{cpuFeatureIndex(.x86, "pclmul")};
    const has_sse2 = b.emit(.{ .cpu_has = .{ .features = &sse2 } }, .bool);
    const has_crc = b.emit(.{ .cpu_has = .{ .features = &crc } }, .bool);
    const has_pclmul = b.emit(.{ .cpu_has = .{ .features = &pclmul } }, .bool);
    const both = b.emit(.{ .bool_and = .{ .lhs = has_sse2, .rhs = has_crc } }, .bool);
    const all = b.emit(.{ .bool_or = .{ .lhs = both, .rhs = has_pclmul } }, .bool);
    b.ret(all, .bool);
    b.finalize();

    var emitter = LLVMEmitter.init(alloc, &module, "test_cpu_has", .{ .triple = "x86_64-linux-gnu" });
    defer emitter.deinit();
    emitter.emit();
    try std.testing.expect(emitter.verify());
    const ir_str = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "@__sx_cpu_features = internal global i64 0, align 8") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "load atomic i64, ptr @__sx_cpu_features monotonic, align 8") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "define internal i64 @__sx_cpu_probe() #") != null);
}

fn wideVectorIr(alloc: std.mem.Allocator, config: @import("../target.zig").TargetConfig) ![]const u8 {
    var module = Module.init(alloc);
    defer module.deinit();
    const vec = module.types.vectorOf(.i32, 8);
    var b = Builder.init(&module);
    _ = b.beginFunction(str(&module, "wide"), &.{.{ .name = str(&module, "a"), .ty = vec }}, vec);
    b.switchToBlock(b.appendBlock(str(&module, "entry"), &.{}));
    b.ret(Ref.fromIndex(0), vec);
    b.finalize();
    var emitter = LLVMEmitter.init(alloc, &module, "test_wide_vector", config);
    defer emitter.deinit();
    emitter.emit();
    try std.testing.expect(emitter.verify());
    return alloc.dupe(u8, emitter.dumpToString());
}

test "the default ABI passes a vector wider than the baseline's vector registers by address on x86-64" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { config: @import("../target.zig").TargetConfig, signature: []const u8 }{
        .{ .config = .{ .triple = "x86_64-linux-gnu" }, .signature = "@sx.wide(ptr sret(<8 x i32>) %0, ptr %1)" },
        .{ .config = .{ .triple = "x86_64-linux-gnu", .cpu = "x86-64-v3" }, .signature = "<8 x i32> @sx.wide(<8 x i32> %0)" },
        .{ .config = .{ .triple = "aarch64-linux-gnu" }, .signature = "<8 x i32> @sx.wide(<8 x i32> %0)" },
    };
    for (cases) |case| {
        const text = try wideVectorIr(alloc, case.config);
        defer alloc.free(text);
        if (std.mem.indexOf(u8, text, case.signature) == null) std.debug.print("expected '{s}' in:\n{s}\n", .{ case.signature, text });
        try std.testing.expect(std.mem.indexOf(u8, text, case.signature) != null);
    }
}

fn wideIntrinsicIr(alloc: std.mem.Allocator, config: @import("../target.zig").TargetConfig) ![]const u8 {
    var module = Module.init(alloc);
    defer module.deinit();
    const words = module.types.vectorOf(.i16, 16);
    const sums = module.types.vectorOf(.i32, 8);
    const params = [_]Function.Param{
        .{ .name = str(&module, "a"), .ty = words },
        .{ .name = str(&module, "b"), .ty = words },
    };
    const avx2 = [_]u16{cpuFeatureIndex(.x86, "avx2")};
    var declaration = Function.init(str(&module, "pmaddwd256"), &params, sums);
    declaration.llvm_intrinsic = str(&module, "llvm.x86.avx2.pmadd.wd");
    declaration.cpu_features = &avx2;
    const intrinsic = module.addFunction(declaration);
    var b = Builder.init(&module);
    _ = b.beginFunction(str(&module, "madd"), &params, sums);
    b.switchToBlock(b.appendBlock(str(&module, "entry"), &.{}));
    const result = b.emit(.{ .call_llvm_intrinsic = .{
        .callee = intrinsic,
        .args = &.{ Ref.fromIndex(0), Ref.fromIndex(1) },
    } }, sums);
    b.ret(result, sums);
    b.finalize();
    var emitter = LLVMEmitter.init(alloc, &module, "test_wide_intrinsic", config);
    defer emitter.deinit();
    emitter.emit();
    try std.testing.expect(emitter.verify());
    return alloc.dupe(u8, emitter.dumpToString());
}

test "an intrinsic wrapper takes and gives a vector wider than the baseline's vector registers by address on x86-64" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { config: @import("../target.zig").TargetConfig, wrapper: []const u8 }{
        .{ .config = .{ .triple = "x86_64-linux-gnu", .cpu = "generic" }, .wrapper = "define internal void @__sx_intrinsic.llvm.x86.avx2.pmadd.wd(ptr %0, ptr %1, ptr %2)" },
        .{ .config = .{ .triple = "x86_64-linux-gnu", .cpu = "x86-64-v3" }, .wrapper = "define internal <8 x i32> @__sx_intrinsic.llvm.x86.avx2.pmadd.wd(<16 x i16> %0, <16 x i16> %1)" },
    };
    for (cases) |case| {
        const text = try wideIntrinsicIr(alloc, case.config);
        defer alloc.free(text);
        if (std.mem.indexOf(u8, text, case.wrapper) == null) std.debug.print("expected '{s}' in:\n{s}\n", .{ case.wrapper, text });
        try std.testing.expect(std.mem.indexOf(u8, text, case.wrapper) != null);
    }
}

/// `f(dst, src, n: i32, m: u16)` holding each byte-memory builtin and a trap,
/// as LLVM text for `config`.
fn byteMemoryIr(alloc: std.mem.Allocator, config: @import("../target.zig").TargetConfig) ![]const u8 {
    var module = Module.init(alloc);
    defer module.deinit();
    const ptr = module.types.ptrTo(.void);
    var b = Builder.init(&module);
    _ = b.beginFunction(str(&module, "f"), &.{
        .{ .name = str(&module, "dst"), .ty = ptr },
        .{ .name = str(&module, "src"), .ty = ptr },
        .{ .name = str(&module, "n"), .ty = .i32 },
        .{ .name = str(&module, "m"), .ty = .u16 },
    }, .void);
    b.switchToBlock(b.appendBlock(str(&module, "entry"), &.{}));
    const dst = Ref.fromIndex(0);
    const src = Ref.fromIndex(1);
    const n = Ref.fromIndex(2);
    const m = Ref.fromIndex(3);
    _ = b.callBuiltin(.mem_copy, &.{ dst, src, b.constInt(8, .i64) }, .void);
    _ = b.callBuiltin(.mem_move, &.{ dst, src, n }, .void);
    _ = b.callBuiltin(.mem_set, &.{ dst, b.constInt(7, .u8), m }, .void);
    _ = b.callBuiltin(.mem_cmp, &.{ dst, src, b.constInt(4, .i64) }, .i32);
    _ = b.callBuiltin(.mem_cmp, &.{ dst, src, n }, .i32);
    _ = b.callBuiltin(.trap, &.{}, .noreturn);
    b.emitUnreachable();
    b.finalize();
    var emitter = LLVMEmitter.init(alloc, &module, "test_byte_memory", config);
    defer emitter.deinit();
    emitter.emit();
    try std.testing.expect(emitter.verify());
    return alloc.dupe(u8, emitter.dumpToString());
}

test "the byte-memory builtins take the length at the target size type, and only a variable memcmp length tests for 0" {
    const alloc = std.testing.allocator;
    const text = try byteMemoryIr(alloc, .{});
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "@llvm.memcpy.p0.p0.i64(ptr align 1 %0, ptr align 1 %1, i64 8, i1 false)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "sext i32 %2 to i64") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "@llvm.memmove.p0.p0.i64(") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zext i16 %3 to i64") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "@llvm.memset.p0.i64(ptr align 1 %0, i8 7,") != null);
    try std.testing.expectEqual(@as(usize, 2), countOccurrences(text, "call i32 @memcmp("));
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(text, "icmp eq"));
    try std.testing.expect(std.mem.indexOf(u8, text, "call void @llvm.trap()\n  unreachable") != null);

    const wasm = try byteMemoryIr(alloc, .{ .triple = "wasm32-unknown-emscripten" });
    defer alloc.free(wasm);
    try std.testing.expect(std.mem.indexOf(u8, wasm, "@llvm.memcpy.p0.p0.i32(ptr align 1 %0, ptr align 1 %1, i32 8, i1 false)") != null);
    try std.testing.expect(std.mem.indexOf(u8, wasm, "zext i16 %3 to i32") != null);
}

test "string equality gives true for two empty strings before it calls memcmp" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();
    var b = Builder.init(&module);
    const fid = b.beginFunction(str(&module, "same"), &.{
        .{ .name = str(&module, "a"), .ty = .string },
        .{ .name = str(&module, "b"), .ty = .string },
    }, .bool);
    module.getFunctionMut(fid).linkage = .external;
    b.switchToBlock(b.appendBlock(str(&module, "entry"), &.{}));
    const eq = b.emit(.{ .str_eq = .{ .lhs = Ref.fromIndex(0), .rhs = Ref.fromIndex(1), .elem_size = 1 } }, .bool);
    b.ret(eq, .bool);
    b.finalize();
    var emitter = LLVMEmitter.init(alloc, &module, "test_empty_string_eq", .{});
    defer emitter.deinit();
    emitter.emit();
    try std.testing.expect(emitter.verify());
    const text = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, text, "br i1 %str.len_eq, label %str.nonempty, label %str.merge") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "%str.empty = icmp eq i64 %str.ll, 0\n  br i1 %str.empty, label %str.merge, label %str.memcmp") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[ true, %str.nonempty ]") != null);
}

test "a memcmp of 0 bytes is the constant 0 and declares no memcmp" {
    const alloc = std.testing.allocator;
    var module = Module.init(alloc);
    defer module.deinit();
    const ptr = module.types.ptrTo(.void);
    var b = Builder.init(&module);
    const fid = b.beginFunction(str(&module, "f"), &.{
        .{ .name = str(&module, "a"), .ty = ptr },
        .{ .name = str(&module, "b"), .ty = ptr },
    }, .i32);
    module.getFunctionMut(fid).linkage = .external;
    b.switchToBlock(b.appendBlock(str(&module, "entry"), &.{}));
    const order = b.callBuiltin(.mem_cmp, &.{ Ref.fromIndex(0), Ref.fromIndex(1), b.constInt(0, .i64) }, .i32);
    b.ret(order, .i32);
    b.finalize();
    var emitter = LLVMEmitter.init(alloc, &module, "test_zero_length_compare", .{});
    defer emitter.deinit();
    emitter.emit();
    try std.testing.expect(emitter.verify());
    const text = emitter.dumpToString();
    try std.testing.expect(std.mem.indexOf(u8, text, "ret i32 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "memcmp") == null);
}
