const std = @import("std");
const ast = @import("../ast.zig");
const Node = ast.Node;

const ir_mod = @import("ir.zig");
const TypeId = ir_mod.TypeId;
const Ref = ir_mod.Ref;
const FuncId = ir_mod.FuncId;
const Lowering = ir_mod.Lowering;

const parser = @import("../parser.zig");
const imports = @import("../imports.zig");

test "lower: simple function with arithmetic" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();

    // Build a minimal AST: add :: (a: i64, b: i64) -> i64 { return a + b; }
    const a_type = alloc.create(Node) catch unreachable;
    a_type.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    const b_type = alloc.create(Node) catch unreachable;
    b_type.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    const ret_type = alloc.create(Node) catch unreachable;
    ret_type.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };

    const a_ident = alloc.create(Node) catch unreachable;
    a_ident.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .identifier = .{ .name = "a" } } };
    const b_ident = alloc.create(Node) catch unreachable;
    b_ident.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .identifier = .{ .name = "b" } } };

    const add_expr = alloc.create(Node) catch unreachable;
    add_expr.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .binary_op = .{
        .op = .add,
        .lhs = a_ident,
        .rhs = b_ident,
    } } };

    const ret_stmt = alloc.create(Node) catch unreachable;
    ret_stmt.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .return_expr = .{ .value = add_expr } } };

    const body = alloc.create(Node) catch unreachable;
    const stmts: []const *Node = &.{ret_stmt};
    body.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .block = .{ .stmts = stmts } } };

    defer alloc.destroy(a_type);
    defer alloc.destroy(b_type);
    defer alloc.destroy(ret_type);
    defer alloc.destroy(a_ident);
    defer alloc.destroy(b_ident);
    defer alloc.destroy(add_expr);
    defer alloc.destroy(ret_stmt);
    defer alloc.destroy(body);

    const params: []const ast.Param = &.{
        .{ .name = "a", .name_span = .{ .start = 0, .end = 0 }, .type_expr = a_type },
        .{ .name = "b", .name_span = .{ .start = 0, .end = 0 }, .type_expr = b_type },
    };

    const fn_decl = ast.FnDecl{
        .name = "add",
        .params = params,
        .return_type = ret_type,
        .body = body,
    };

    var lowering = Lowering.init(&module);
    lowering.lowerFunction(&fn_decl, "add", false);

    // Verify
    try std.testing.expectEqual(@as(usize, 1), module.functions.items.len);
    const func = module.getFunction(FuncId.fromIndex(0));
    try std.testing.expectEqual(@as(usize, 2), func.params.len);
    try std.testing.expectEqual(TypeId.i64, func.ret);
    try std.testing.expect(func.blocks.items.len > 0);

    // Print the IR to verify it looks reasonable
    const print_mod = @import("print.zig");
    var aw = std.Io.Writer.Allocating.init(alloc);
    try print_mod.printModule(&module, &aw.writer);
    var result = aw.writer.toArrayList();
    defer result.deinit(alloc);

    const output = result.items;
    try std.testing.expect(std.mem.indexOf(u8, output, "func @add") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "entry:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "add %") != null or std.mem.indexOf(u8, output, "ret %") != null);
}

test "literal pack spread keeps diagnostics when argument metadata is shorter than arity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, "", "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    _ = lowering.builder.beginFunction(module.types.internString("spread"), &.{}, .void);
    const entry = lowering.builder.appendBlock(module.types.internString("entry"), &.{});
    lowering.builder.switchToBlock(entry);

    const span = ast.Span{ .start = 0, .end = 0 };
    var value = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    var operand = Node{ .span = span, .data = .{ .identifier = .{ .name = "xs" } } };
    var spread = Node{ .span = span, .data = .{ .spread_expr = .{ .operand = &operand } } };
    var counts = std.StringHashMap(u32).init(alloc);
    try counts.put("xs", 2);
    lowering.pack_param_count = counts;
    var nodes = std.StringHashMap([]const *const Node).init(alloc);
    try nodes.put("xs", &.{&value});
    lowering.pack_arg_nodes = nodes;
    const target = module.types.internProduct(&.{ .i64, .i64 }, null);
    lowering.target_type = target;
    const result = lowering.lowerStructLiteral(&.{ .struct_name = null, .field_inits = &.{.{ .name = null, .value = &spread }} }, span);
    try std.testing.expectEqual(target, lowering.builder.getRefType(result));
    try std.testing.expect(diagnostics.hasErrors());
}

test "an unknown name lowers to a poison typed .unresolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, "", "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    _ = lowering.builder.beginFunction(module.types.internString("probe"), &.{}, .void);
    lowering.builder.switchToBlock(lowering.builder.appendBlock(module.types.internString("entry"), &.{}));

    var nope = Node{ .span = .{ .start = 0, .end = 4 }, .data = .{ .identifier = .{ .name = "nope" } } };
    const value = lowering.lowerExpr(&nope);
    try std.testing.expect(diagnostics.hasErrors());
    try std.testing.expectEqual(ir_mod.Op.poison, lowering.builder.getRefOp(value).?);
    try std.testing.expectEqual(TypeId.unresolved, lowering.builder.getRefType(value));
}

test "a poison counts the error a pass with no diagnostics list suppressed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);
    _ = lowering.builder.beginFunction(module.types.internString("muted"), &.{}, .void);
    lowering.builder.switchToBlock(lowering.builder.appendBlock(module.types.internString("entry"), &.{}));
    _ = lowering.poison(.i64);
    try std.testing.expectEqual(@as(usize, 1), lowering.muted_errors);

    var diagnostics = errors.DiagnosticList.init(alloc, "", "test.sx");
    lowering.diagnostics = &diagnostics;
    diagnostics.add(.err, "reported", .{ .start = 0, .end = 0 });
    _ = lowering.poison(.i64);
    try std.testing.expectEqual(@as(usize, 1), lowering.muted_errors);
}

test "a typeless instruction a pass with no diagnostics list appends is a poison that counts the suppressed error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);
    lowering.installRecovery();
    _ = lowering.builder.beginFunction(module.types.internString("muted"), &.{}, .void);
    lowering.builder.switchToBlock(lowering.builder.appendBlock(module.types.internString("entry"), &.{}));
    const value = lowering.builder.constUndef(.unresolved);
    try std.testing.expectEqual(ir_mod.Op.poison, lowering.builder.getRefOp(value).?);
    try std.testing.expectEqual(@as(usize, 1), lowering.muted_errors);
    try std.testing.expectEqual(@as(usize, 0), lowering.poisons_before_error.count());
}

test "a poison emitted while no error stands counts against its body, and one after an error does not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, "", "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.installRecovery();
    const fid = lowering.builder.beginFunction(module.types.internString("early"), &.{}, .void);
    lowering.builder.switchToBlock(lowering.builder.appendBlock(module.types.internString("entry"), &.{}));
    _ = lowering.builder.constUndef(.unresolved);
    try std.testing.expectEqual(@as(u32, 1), lowering.poisons_before_error.get(fid).?.count);

    diagnostics.add(.err, "reported", .{ .start = 0, .end = 0 });
    _ = lowering.poison(.i64);
    _ = lowering.builder.constUndef(.unresolved);
    try std.testing.expectEqual(@as(u32, 1), lowering.poisons_before_error.get(fid).?.count);
    try std.testing.expectEqual(@as(usize, 0), lowering.muted_errors);
}

test "a poison's count leaves with its body when the body returns to its stub" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, "", "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.installRecovery();
    const name = module.types.internString("waits");
    const fid = lowering.builder.declareExtern(name, &.{}, .void);
    const stub = module.getFunction(fid).*;
    module.promoteStub(fid);
    _ = lowering.builder.enterFunction(fid);
    lowering.builder.switchToBlock(lowering.builder.appendBlock(module.types.internString("entry"), &.{}));
    _ = lowering.poison(.i64);
    try std.testing.expect(lowering.poisons_before_error.contains(fid));
    lowering.builder.retVoid();
    lowering.builder.finalize();

    lowering.expansion.folding = true;
    lowering.expansion.awaited = "a name to be declared";
    lowering.declaredBodyEnded(fid, stub, "waits");
    try std.testing.expect(!lowering.poisons_before_error.contains(fid));
    try std.testing.expect(module.getFunction(fid).is_extern);
}

test "lower: writable slice ptr keeps pointer type on wasm32" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const source = try alloc.dupeZ(u8,
        \\main :: () {
        \\    bytes : []u8 = .[];
        \\    data : [*]u8 = ---;
        \\    bytes.ptr = data;
        \\}
        \\
    );
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    module.types.pointer_size = 4;
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);

    try std.testing.expect(!diagnostics.hasErrors());
}

test "lower: function values reach a matching callable slot on wasm32" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const source = try alloc.dupeZ(u8,
        \\Callback :: (value: i64) -> i64;
        \\Holder :: struct { callback: Callback; }
        \\accept :: (value: i64) -> i64 => value + 1;
        \\invoke :: (callback: Callback) -> i64 => callback(40);
        \\main :: () -> i64 {
        \\    inferred := accept;
        \\    annotated : Callback = accept;
        \\    holder := Holder{ callback = accept };
        \\    holder.callback = accept;
        \\    return inferred(annotated(holder.callback(invoke(accept))));
        \\}
        \\
    );
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    module.types.pointer_size = 4;
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);

    try std.testing.expect(!diagnostics.hasErrors());
}

test "formation lambda parameters carry concrete initializer sites" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = try alloc.dupeZ(u8,
        \\main :: () {
        \\    recipe := |value: $I/@Init(i64)| 1;
        \\    recipe(7);
        \\}
    );
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    var has_initializer_param = false;
    for (module.functions.items) |func| {
        for (func.params) |param| {
            if (module.types.initSiteOf(param.ty)) |site| {
                has_initializer_param = true;
                try std.testing.expect(site != 0);
            }
        }
    }
    try std.testing.expect(has_initializer_param);
}

test "lower: instructions carry their AST node's source span" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();

    // probe :: (a: i64, b: i64) -> i64 { return a + b; } — the `a + b` node
    // gets a distinctive span so we can find the emitted `add` instruction and
    // assert it was stamped (not left at the empty {0,0} default).
    const a_type = alloc.create(Node) catch unreachable;
    a_type.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    const b_type = alloc.create(Node) catch unreachable;
    b_type.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    const ret_type = alloc.create(Node) catch unreachable;
    ret_type.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    const a_ident = alloc.create(Node) catch unreachable;
    a_ident.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .identifier = .{ .name = "a" } } };
    const b_ident = alloc.create(Node) catch unreachable;
    b_ident.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .identifier = .{ .name = "b" } } };
    const add_expr = alloc.create(Node) catch unreachable;
    add_expr.* = .{ .span = .{ .start = 42, .end = 47 }, .data = .{ .binary_op = .{ .op = .add, .lhs = a_ident, .rhs = b_ident } } };
    const ret_stmt = alloc.create(Node) catch unreachable;
    ret_stmt.* = .{ .span = .{ .start = 30, .end = 50 }, .data = .{ .return_expr = .{ .value = add_expr } } };
    const body = alloc.create(Node) catch unreachable;
    const stmts: []const *Node = &.{ret_stmt};
    body.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .block = .{ .stmts = stmts } } };
    defer {
        alloc.destroy(a_type);
        alloc.destroy(b_type);
        alloc.destroy(ret_type);
        alloc.destroy(a_ident);
        alloc.destroy(b_ident);
        alloc.destroy(add_expr);
        alloc.destroy(ret_stmt);
        alloc.destroy(body);
    }

    const params: []const ast.Param = &.{
        .{ .name = "a", .name_span = .{ .start = 0, .end = 0 }, .type_expr = a_type },
        .{ .name = "b", .name_span = .{ .start = 0, .end = 0 }, .type_expr = b_type },
    };
    const fn_decl = ast.FnDecl{ .name = "probe", .params = params, .return_type = ret_type, .body = body };

    var lowering = Lowering.init(&module);
    lowering.lowerFunction(&fn_decl, "probe", false);

    // Find the `add` instruction and assert it carries the `a + b` span.
    const func = module.getFunction(FuncId.fromIndex(0));
    var found = false;
    for (func.blocks.items) |blk| {
        for (blk.insts.items) |inst| {
            if (inst.op == .add) {
                try std.testing.expectEqual(@as(u32, 42), inst.span.start);
                try std.testing.expectEqual(@as(u32, 47), inst.span.end);
                found = true;
            }
        }
    }
    try std.testing.expect(found);
}

test "lower: if/else generates basic blocks" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();

    // Build AST: test :: (c: bool) -> i64 { if c { return 1; } else { return 2; } }
    // The condition must be a runtime value (a param) — a constant `if true`
    // is folded by lowering to a single block, defeating the branch test.
    const cond_node = alloc.create(Node) catch unreachable;
    defer alloc.destroy(cond_node);
    cond_node.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .identifier = .{ .name = "c" } } };

    const cond_ty = alloc.create(Node) catch unreachable;
    defer alloc.destroy(cond_ty);
    cond_ty.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .type_expr = .{ .name = "bool", .is_generic = false } } };

    const ret1_val = alloc.create(Node) catch unreachable;
    defer alloc.destroy(ret1_val);
    ret1_val.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .int_literal = .{ .value = 1 } } };

    const ret2_val = alloc.create(Node) catch unreachable;
    defer alloc.destroy(ret2_val);
    ret2_val.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .int_literal = .{ .value = 2 } } };

    const then_ret = alloc.create(Node) catch unreachable;
    defer alloc.destroy(then_ret);
    then_ret.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .return_expr = .{ .value = ret1_val } } };

    const else_ret = alloc.create(Node) catch unreachable;
    defer alloc.destroy(else_ret);
    else_ret.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .return_expr = .{ .value = ret2_val } } };

    const then_body = alloc.create(Node) catch unreachable;
    defer alloc.destroy(then_body);
    then_body.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .block = .{ .stmts = &.{then_ret} } } };

    const else_body = alloc.create(Node) catch unreachable;
    defer alloc.destroy(else_body);
    else_body.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .block = .{ .stmts = &.{else_ret} } } };

    const if_node = alloc.create(Node) catch unreachable;
    defer alloc.destroy(if_node);
    if_node.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .if_expr = .{
        .condition = cond_node,
        .then_branch = then_body,
        .else_branch = else_body,
        .is_inline = false,
    } } };

    const fn_body = alloc.create(Node) catch unreachable;
    defer alloc.destroy(fn_body);
    fn_body.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .block = .{ .stmts = &.{if_node} } } };

    const ret_type = alloc.create(Node) catch unreachable;
    defer alloc.destroy(ret_type);
    ret_type.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };

    const fn_decl = ast.FnDecl{
        .name = "test_if",
        .params = &.{.{ .name = "c", .name_span = .{ .start = 0, .end = 0 }, .type_expr = cond_ty }},
        .return_type = ret_type,
        .body = fn_body,
    };

    var lowering = Lowering.init(&module);
    lowering.lowerFunction(&fn_decl, "test_if", false);

    // Verify: should have 4 blocks (entry, if.then, if.else, if.merge)
    const func = module.getFunction(FuncId.fromIndex(0));
    try std.testing.expectEqual(@as(usize, 4), func.blocks.items.len);

    // Print and verify structure
    const print_mod = @import("print.zig");
    var aw = std.Io.Writer.Allocating.init(alloc);
    try print_mod.printModule(&module, &aw.writer);
    var result = aw.writer.toArrayList();
    defer result.deinit(alloc);
    const output = result.items;

    try std.testing.expect(std.mem.indexOf(u8, output, "cond_br") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "if.then") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "if.else") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "if.merge") != null);
}

test "lower: while loop generates header/body/exit blocks" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();

    // Build AST: loop :: () { while true { break; } }
    const cond_node = alloc.create(Node) catch unreachable;
    defer alloc.destroy(cond_node);
    cond_node.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .bool_literal = .{ .value = true } } };

    const break_node = alloc.create(Node) catch unreachable;
    defer alloc.destroy(break_node);
    break_node.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .break_expr };

    const while_body = alloc.create(Node) catch unreachable;
    defer alloc.destroy(while_body);
    while_body.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .block = .{ .stmts = &.{break_node} } } };

    const while_node = alloc.create(Node) catch unreachable;
    defer alloc.destroy(while_node);
    while_node.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .while_expr = .{
        .condition = cond_node,
        .body = while_body,
    } } };

    const fn_body = alloc.create(Node) catch unreachable;
    defer alloc.destroy(fn_body);
    fn_body.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .block = .{ .stmts = &.{while_node} } } };

    const fn_decl = ast.FnDecl{
        .name = "loop_test",
        .params = &.{},
        .return_type = null,
        .body = fn_body,
    };

    var lowering = Lowering.init(&module);
    lowering.lowerFunction(&fn_decl, "loop_test", false);

    // Verify: should have 4 blocks (entry, while.hdr, while.body, while.exit)
    const func = module.getFunction(FuncId.fromIndex(0));
    try std.testing.expectEqual(@as(usize, 4), func.blocks.items.len);

    // Print and verify structure
    const print_mod = @import("print.zig");
    var aw = std.Io.Writer.Allocating.init(alloc);
    try print_mod.printModule(&module, &aw.writer);
    var result = aw.writer.toArrayList();
    defer result.deinit(alloc);
    const output = result.items;

    try std.testing.expect(std.mem.indexOf(u8, output, "while.hdr") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "while.body") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "while.exit") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "cond_br") != null);
}

test "lower: objcTypeEncodingFromSignature emits primitive shapes" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // Niladic void method: -(void)greet  →  "v@:"
    const e1 = try lowering.objc().objcTypeEncodingFromSignature(.void, &.{}, null);
    defer alloc.free(e1);
    try std.testing.expectEqualStrings("v@:", e1);

    // Returns i32, takes i32: -(int)add:(int)x  →  "i@:i"
    const e2 = try lowering.objc().objcTypeEncodingFromSignature(.i32, &.{.i32}, null);
    defer alloc.free(e2);
    try std.testing.expectEqualStrings("i@:i", e2);

    // i64 return, two i64 args: "q@:qq"
    const e3 = try lowering.objc().objcTypeEncodingFromSignature(.i64, &.{ .i64, .i64 }, null);
    defer alloc.free(e3);
    try std.testing.expectEqualStrings("q@:qq", e3);

    // BOOL return (i8): "c@:"
    const e4 = try lowering.objc().objcTypeEncodingFromSignature(.i8, &.{}, null);
    defer alloc.free(e4);
    try std.testing.expectEqualStrings("c@:", e4);

    // Float/double: "f@:d"
    const e5 = try lowering.objc().objcTypeEncodingFromSignature(.f32, &.{.f64}, null);
    defer alloc.free(e5);
    try std.testing.expectEqualStrings("f@:d", e5);

    // bool (i1) is `B` — distinct from BOOL (`c`).
    const e6 = try lowering.objc().objcTypeEncodingFromSignature(.bool, &.{.bool}, null);
    defer alloc.free(e6);
    try std.testing.expectEqualStrings("B@:B", e6);

    // usize / isize on the 64-bit target.
    const e7 = try lowering.objc().objcTypeEncodingFromSignature(.usize, &.{.isize}, null);
    defer alloc.free(e7);
    try std.testing.expectEqualStrings("Q@:q", e7);

    // Unsigned variants u8/u16/u32/u64.
    const e8 = try lowering.objc().objcTypeEncodingFromSignature(.u32, &.{ .u8, .u16, .u64 }, null);
    defer alloc.free(e8);
    try std.testing.expectEqualStrings("I@:CSQ", e8);
}

test "lower: objcTypeEncodingFromSignature emits pointer shapes" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // Generic `*void` → `^v`.
    const void_ptr = module.types.ptrTo(.void);
    const e1 = try lowering.objc().objcTypeEncodingFromSignature(void_ptr, &.{void_ptr}, null);
    defer alloc.free(e1);
    try std.testing.expectEqualStrings("^v@:^v", e1);

    // `[*]u8` C-string carrier → `*`.
    const u8_many = module.types.intern(.{ .many_pointer = .{ .element = .u8 } });
    const e2 = try lowering.objc().objcTypeEncodingFromSignature(.void, &.{u8_many}, null);
    defer alloc.free(e2);
    try std.testing.expectEqualStrings("v@:*", e2);

    // `[*]i32` (non-u8 many-pointer) → `^v`.
    const i32_many = module.types.intern(.{ .many_pointer = .{ .element = .i32 } });
    const e3 = try lowering.objc().objcTypeEncodingFromSignature(.void, &.{i32_many}, null);
    defer alloc.free(e3);
    try std.testing.expectEqualStrings("v@:^v", e3);
}

// sx-defined @ObjcClass state struct construction.
test "lower: objcDefinedStateStructType collects user-declared fields" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // Synthesize a @ObjcClass("SxFoo") { counter: i32; ticks: i64; } AST.
    const span = ast.Span{ .start = 0, .end = 0 };
    const counter_type = try alloc.create(Node);
    defer alloc.destroy(counter_type);
    counter_type.* = .{ .span = span, .data = .{ .type_expr = .{ .name = "i32", .is_generic = false } } };
    const ticks_type = try alloc.create(Node);
    defer alloc.destroy(ticks_type);
    ticks_type.* = .{ .span = span, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };

    const members = [_]ast.RuntimeClassMember{
        .{ .field = .{ .name = "counter", .field_type = counter_type } },
        .{ .field = .{ .name = "ticks", .field_type = ticks_type } },
    };
    const fcd = ast.RuntimeClassDecl{
        .name = "SxFoo",
        .runtime_path = "SxFoo",
        .runtime = .objc_class,
        .members = &members,
        .is_extern = false,
        .is_main = false,
    };

    const state_ty = lowering.objc().objcDefinedStateStructType(&fcd);
    const info = module.types.get(state_ty);
    try std.testing.expectEqual(@as(std.meta.Tag(@TypeOf(info)), .@"struct"), std.meta.activeTag(info));

    const s = info.@"struct";
    try std.testing.expectEqualStrings("__SxFooState", module.types.getString(s.name));
    try std.testing.expectEqual(@as(usize, 2), s.fields.len);
    try std.testing.expectEqualStrings("counter", module.types.getString(s.fields[0].name));
    try std.testing.expectEqual(TypeId.i32, s.fields[0].ty);
    try std.testing.expectEqualStrings("ticks", module.types.getString(s.fields[1].name));
    try std.testing.expectEqual(TypeId.i64, s.fields[1].ty);

    // Idempotency: a second call returns the same TypeId (cache hit on name).
    const state_ty2 = lowering.objc().objcDefinedStateStructType(&fcd);
    try std.testing.expectEqual(state_ty, state_ty2);
}

test "lower: objcDefinedStateStructType handles empty field set" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    const fcd = ast.RuntimeClassDecl{
        .name = "SxEmpty",
        .runtime_path = "SxEmpty",
        .runtime = .objc_class,
        .members = &.{},
        .is_extern = false,
        .is_main = false,
    };

    const state_ty = lowering.objc().objcDefinedStateStructType(&fcd);
    const info = module.types.get(state_ty);
    try std.testing.expectEqualStrings("__SxEmptyState", module.types.getString(info.@"struct".name));
    try std.testing.expectEqual(@as(usize, 0), info.@"struct".fields.len);
}

test "lower: objcDefinedStateStructType skips non-field members" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // Mix in extends = and method members — only `.field` contributes.
    const span = ast.Span{ .start = 0, .end = 0 };
    const counter_type = try alloc.create(Node);
    defer alloc.destroy(counter_type);
    counter_type.* = .{ .span = span, .data = .{ .type_expr = .{ .name = "i32", .is_generic = false } } };

    const members = [_]ast.RuntimeClassMember{
        .{ .extends = "NSObject" },
        .{ .field = .{ .name = "counter", .field_type = counter_type } },
        .{ .implements = "UIApplicationDelegate" },
    };
    const fcd = ast.RuntimeClassDecl{
        .name = "SxMixed",
        .runtime_path = "SxMixed",
        .runtime = .objc_class,
        .members = &members,
        .is_extern = false,
        .is_main = false,
    };

    const state_ty = lowering.objc().objcDefinedStateStructType(&fcd);
    const info = module.types.get(state_ty);
    try std.testing.expectEqual(@as(usize, 1), info.@"struct".fields.len);
    try std.testing.expectEqualStrings("counter", module.types.getString(info.@"struct".fields[0].name));
}

test "lower: objcTypeEncodingFromSignature emits @ for Obj-C class pointers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // Synthesize a runtime Obj-C class entry so the encoder recognises
    // `*NSString` as an object pointer.
    const ns_name = module.types.internString("NSString");
    const ns_struct = module.types.intern(.{ .@"struct" = .{ .name = ns_name, .fields = &.{} } });
    const ns_ptr = module.types.ptrTo(ns_struct);
    var ns_fcd = ast.RuntimeClassDecl{
        .name = "NSString",
        .runtime_path = "NSString",
        .runtime = .objc_class,
        .members = &.{},
        .is_extern = true,
        .is_main = false,
    };
    const ns_id = lowering.program_index.synthetic("NSString", null);
    lowering.program_index.put(.runtime_class, ns_id, "NSString", &ns_fcd);
    lowering.program_index.bindRuntimeClassType(ns_struct, ns_id);

    // Return *NSString, no args: "@@:"
    const e1 = try lowering.objc().objcTypeEncodingFromSignature(ns_ptr, &.{}, null);
    defer alloc.free(e1);
    try std.testing.expectEqualStrings("@@:", e1);

    // Return *NSString, take *NSString: "@@:@"
    const e2 = try lowering.objc().objcTypeEncodingFromSignature(ns_ptr, &.{ns_ptr}, null);
    defer alloc.free(e2);
    try std.testing.expectEqualStrings("@@:@", e2);
}

test "lower: objcTypeEncodingFromSignature unwraps optional to wire type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // Runtime-class `*NSString` so the encoder recognises it as `@`.
    const ns_name = module.types.internString("NSString");
    const ns_struct = module.types.intern(.{ .@"struct" = .{ .name = ns_name, .fields = &.{} } });
    const ns_ptr = module.types.ptrTo(ns_struct);
    var ns_fcd = ast.RuntimeClassDecl{
        .name = "NSString",
        .runtime_path = "NSString",
        .runtime = .objc_class,
        .members = &.{},
        .is_extern = true,
        .is_main = false,
    };
    const ns_id = lowering.program_index.synthetic("NSString", null);
    lowering.program_index.put(.runtime_class, ns_id, "NSString", &ns_fcd);
    lowering.program_index.bindRuntimeClassType(ns_struct, ns_id);

    // `?i64 -> ?*NSString` collapses to `q -> @` at the Obj-C boundary.
    const opt_i64 = module.types.optionalOf(.i64);
    const opt_ns = module.types.optionalOf(ns_ptr);
    const e1 = try lowering.objc().objcTypeEncodingFromSignature(opt_ns, &.{opt_i64}, null);
    defer alloc.free(e1);
    try std.testing.expectEqualStrings("@@:q", e1);

    // Nested optional unwrap (`??f64`) — same as `f64` at the wire.
    const opt_f64 = module.types.optionalOf(.f64);
    const opt_opt_f64 = module.types.optionalOf(opt_f64);
    const e2 = try lowering.objc().objcTypeEncodingFromSignature(.void, &.{opt_opt_f64}, null);
    defer alloc.free(e2);
    try std.testing.expectEqualStrings("v@:d", e2);
}

test "lower: objcTypeEncodingFromSignature emits structs as {Name=fields...}" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // CGPoint :: struct { x: f64; y: f64 } → {CGPoint=dd}
    const cgpoint_name = module.types.internString("CGPoint");
    const cgpoint_x_name = module.types.internString("x");
    const cgpoint_y_name = module.types.internString("y");
    const cgpoint_fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = cgpoint_x_name, .ty = .f64 },
        .{ .name = cgpoint_y_name, .ty = .f64 },
    };
    const cgpoint = module.types.intern(.{ .@"struct" = .{ .name = cgpoint_name, .fields = &cgpoint_fields } });

    // `-(void)setOrigin:(CGPoint)p` → `v@:{CGPoint=dd}`
    const e1 = try lowering.objc().objcTypeEncodingFromSignature(.void, &.{cgpoint}, null);
    defer alloc.free(e1);
    try std.testing.expectEqualStrings("v@:{CGPoint=dd}", e1);

    // `-(CGPoint)origin` → `{CGPoint=dd}@:`
    const e2 = try lowering.objc().objcTypeEncodingFromSignature(cgpoint, &.{}, null);
    defer alloc.free(e2);
    try std.testing.expectEqualStrings("{CGPoint=dd}@:", e2);

    // NSRange ({u64 location; u64 length}) → {_NSRange=QQ} (Apple uses
    // the underscore-prefixed internal name in practice, but we faithfully
    // emit whatever the struct is registered as).
    const nsrange_name = module.types.internString("_NSRange");
    const loc_name = module.types.internString("location");
    const len_name = module.types.internString("length");
    const nsrange_fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = loc_name, .ty = .u64 },
        .{ .name = len_name, .ty = .u64 },
    };
    const nsrange = module.types.intern(.{ .@"struct" = .{ .name = nsrange_name, .fields = &nsrange_fields } });
    const e3 = try lowering.objc().objcTypeEncodingFromSignature(nsrange, &.{ nsrange, .i64 }, null);
    defer alloc.free(e3);
    try std.testing.expectEqualStrings("{_NSRange=QQ}@:{_NSRange=QQ}q", e3);
}

test "lower: objcTypeEncodingFromSignature emits nested structs (CGRect)" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // CGPoint and CGSize, both {f64, f64}.
    const cgpoint_name = module.types.internString("CGPoint");
    const cgsize_name = module.types.internString("CGSize");
    const x_name = module.types.internString("x");
    const y_name = module.types.internString("y");
    const w_name = module.types.internString("width");
    const h_name = module.types.internString("height");

    const cgpoint_fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = x_name, .ty = .f64 },
        .{ .name = y_name, .ty = .f64 },
    };
    const cgsize_fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = w_name, .ty = .f64 },
        .{ .name = h_name, .ty = .f64 },
    };
    const cgpoint = module.types.intern(.{ .@"struct" = .{ .name = cgpoint_name, .fields = &cgpoint_fields } });
    const cgsize = module.types.intern(.{ .@"struct" = .{ .name = cgsize_name, .fields = &cgsize_fields } });

    // CGRect :: struct { origin: CGPoint; size: CGSize } →
    // {CGRect={CGPoint=dd}{CGSize=dd}}
    const cgrect_name = module.types.internString("CGRect");
    const origin_name = module.types.internString("origin");
    const size_name = module.types.internString("size");
    const cgrect_fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = origin_name, .ty = cgpoint },
        .{ .name = size_name, .ty = cgsize },
    };
    const cgrect = module.types.intern(.{ .@"struct" = .{ .name = cgrect_name, .fields = &cgrect_fields } });

    // `-(CGRect)frame` → `{CGRect={CGPoint=dd}{CGSize=dd}}@:`
    const e1 = try lowering.objc().objcTypeEncodingFromSignature(cgrect, &.{}, null);
    defer alloc.free(e1);
    try std.testing.expectEqualStrings("{CGRect={CGPoint=dd}{CGSize=dd}}@:", e1);

    // `-(void)setFrame:(CGRect)f` round-trip.
    const e2 = try lowering.objc().objcTypeEncodingFromSignature(.void, &.{cgrect}, null);
    defer alloc.free(e2);
    try std.testing.expectEqualStrings("v@:{CGRect={CGPoint=dd}{CGSize=dd}}", e2);
}

// ── pure Obj-C decision helpers ──────────────────────────────────
// Lock selector derivation, property-kind classification, and Obj-C
// class-pointer recognition before they move to `ffi_objc.zig`.

fn objcMethod(name: []const u8) ast.RuntimeMethodDecl {
    return .{ .name = name, .params = &.{}, .param_names = &.{}, .return_type = null };
}

test "lower: deriveObjcSelector — niladic / keyword / multi-keyword / override" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // arity 0 → bare name, no colons, not an override.
    const niladic = lowering.objc().deriveObjcSelector(objcMethod("count"), 0);
    try std.testing.expectEqualStrings("count", niladic.sel);
    try std.testing.expectEqual(@as(usize, 0), niladic.keyword_count);
    try std.testing.expectEqual(false, niladic.is_override);

    // arity ≥ 1, no `_` → single trailing colon, one keyword.
    const single = lowering.objc().deriveObjcSelector(objcMethod("setValue"), 1);
    defer alloc.free(single.sel);
    try std.testing.expectEqualStrings("setValue:", single.sel);
    try std.testing.expectEqual(@as(usize, 1), single.keyword_count);
    try std.testing.expectEqual(false, single.is_override);

    // each `_` → `:`, plus a trailing `:`; piece count = (#`_`) + 1.
    const multi = lowering.objc().deriveObjcSelector(objcMethod("setValue_forKey"), 2);
    defer alloc.free(multi.sel);
    try std.testing.expectEqualStrings("setValue:forKey:", multi.sel);
    try std.testing.expectEqual(@as(usize, 2), multi.keyword_count);
    try std.testing.expectEqual(false, multi.is_override);

    // `@ObjcMethod(...)` override: used verbatim, keyword_count = #colons.
    var m = objcMethod("init_with_frame_style");
    m.selector_override = "initWithFrame:style:";
    const overridden = lowering.objc().deriveObjcSelector(m, 2);
    try std.testing.expectEqualStrings("initWithFrame:style:", overridden.sel);
    try std.testing.expectEqual(@as(usize, 2), overridden.keyword_count);
    try std.testing.expectEqual(true, overridden.is_override);
}

test "lower: isObjcClassPointer recognises pointer-to-runtime-Obj-C-class" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // *NSString where NSString is a registered Obj-C class → true.
    const ns_name = module.types.internString("NSString");
    const ns_struct = module.types.intern(.{ .@"struct" = .{ .name = ns_name, .fields = &.{} } });
    const ns_ptr = module.types.ptrTo(ns_struct);
    var ns_fcd = ast.RuntimeClassDecl{
        .name = "NSString",
        .runtime_path = "NSString",
        .runtime = .objc_class,
        .members = &.{},
        .is_extern = true,
        .is_main = false,
    };
    const ns_id = lowering.program_index.synthetic("NSString", null);
    lowering.program_index.put(.runtime_class, ns_id, "NSString", &ns_fcd);
    lowering.program_index.bindRuntimeClassType(ns_struct, ns_id);
    try std.testing.expect(lowering.objc().isObjcClassPointer(ns_ptr));

    // *NSCopying where NSCopying is a registered Obj-C *protocol* → also true
    // (the predicate accepts .objc_class OR .objc_protocol).
    const proto_name = module.types.internString("NSCopying");
    const proto_struct = module.types.intern(.{ .@"struct" = .{ .name = proto_name, .fields = &.{} } });
    const proto_ptr = module.types.ptrTo(proto_struct);
    var proto_fcd = ast.RuntimeClassDecl{
        .name = "NSCopying",
        .runtime_path = "NSCopying",
        .runtime = .objc_protocol,
        .members = &.{},
        .is_extern = true,
        .is_main = false,
    };
    const proto_id = lowering.program_index.synthetic("NSCopying", null);
    lowering.program_index.put(.runtime_class, proto_id, "NSCopying", &proto_fcd);
    lowering.program_index.bindRuntimeClassType(proto_struct, proto_id);
    try std.testing.expect(lowering.objc().isObjcClassPointer(proto_ptr));

    // *Plain where Plain is a non-extern struct → false.
    const plain_name = module.types.internString("Plain");
    const plain_struct = module.types.intern(.{ .@"struct" = .{ .name = plain_name, .fields = &.{} } });
    try std.testing.expect(!lowering.objc().isObjcClassPointer(module.types.ptrTo(plain_struct)));

    // *void and a builtin scalar → false (not object pointers).
    try std.testing.expect(!lowering.objc().isObjcClassPointer(module.types.ptrTo(.void)));
    try std.testing.expect(!lowering.objc().isObjcClassPointer(.i32));
}

test "lower: objcPropertyKind defaults + explicit ARC modifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // Register NSString so `*NSString` resolves to an object pointer.
    const ns_name = module.types.internString("NSString");
    const ns_struct = module.types.intern(.{ .@"struct" = .{ .name = ns_name, .fields = &.{} } });
    var ns_fcd = ast.RuntimeClassDecl{
        .name = "NSString",
        .runtime_path = "NSString",
        .runtime = .objc_class,
        .members = &.{},
        .is_extern = true,
        .is_main = false,
    };
    const ns_id = lowering.program_index.synthetic("NSString", null);
    lowering.program_index.put(.runtime_class, ns_id, "NSString", &ns_fcd);
    lowering.program_index.bindRuntimeClassType(ns_struct, ns_id);

    // Primitive field, no modifiers → assign (the non-object default).
    const prim = ast.RuntimeFieldDecl{ .name = "count", .field_type = typeKeyword(alloc, "i32"), .is_property = true };
    defer alloc.destroy(prim.field_type);
    try std.testing.expect(lowering.objc().objcPropertyKind(prim) == .assign);

    // Object-pointer field, no modifiers → strong (the object default).
    const obj_ty = typeKeyword(alloc, "*NSString");
    defer alloc.destroy(obj_ty);
    const obj_default = ast.RuntimeFieldDecl{ .name = "title", .field_type = obj_ty, .is_property = true };
    try std.testing.expect(lowering.objc().objcPropertyKind(obj_default) == .strong);

    // Protocol-pointer field → also strong by default (same object-pointer
    // predicate accepts .objc_protocol).
    const proto_name = module.types.internString("NSCoding");
    const proto_struct = module.types.intern(.{ .@"struct" = .{ .name = proto_name, .fields = &.{} } });
    var proto_fcd = ast.RuntimeClassDecl{
        .name = "NSCoding",
        .runtime_path = "NSCoding",
        .runtime = .objc_protocol,
        .members = &.{},
        .is_extern = true,
        .is_main = false,
    };
    const proto_id = lowering.program_index.synthetic("NSCoding", null);
    lowering.program_index.put(.runtime_class, proto_id, "NSCoding", &proto_fcd);
    lowering.program_index.bindRuntimeClassType(proto_struct, proto_id);
    const proto_ty = typeKeyword(alloc, "*NSCoding");
    defer alloc.destroy(proto_ty);
    const proto_default = ast.RuntimeFieldDecl{ .name = "coder", .field_type = proto_ty, .is_property = true };
    try std.testing.expect(lowering.objc().objcPropertyKind(proto_default) == .strong);

    // Explicit modifiers on an object pointer win over the default.
    const weak_mods = [_][]const u8{"weak"};
    try std.testing.expect(lowering.objc().objcPropertyKind(.{ .name = "delegate", .field_type = obj_ty, .is_property = true, .property_modifiers = &weak_mods }) == .weak);

    const copy_mods = [_][]const u8{"copy"};
    try std.testing.expect(lowering.objc().objcPropertyKind(.{ .name = "name", .field_type = obj_ty, .is_property = true, .property_modifiers = &copy_mods }) == .copy);

    const assign_mods = [_][]const u8{"assign"};
    try std.testing.expect(lowering.objc().objcPropertyKind(.{ .name = "raw", .field_type = obj_ty, .is_property = true, .property_modifiers = &assign_mods }) == .assign);
}

test "lower: objcPropertyKind rejects ARC ownership on non-object types and ambiguous *void" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, "", "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;

    const i32_ty = typeKeyword(alloc, "i32");
    const void_ptr_ty = typeKeyword(alloc, "*void");

    const copy_mods = [_][]const u8{"copy"};
    const conflict_mods = [_][]const u8{ "strong", "weak" };

    try std.testing.expect(lowering.objc().objcPropertyKind(.{ .name = "a", .field_type = i32_ty, .is_property = true, .property_modifiers = &copy_mods }) == null);
    try std.testing.expect(lowering.objc().objcPropertyKind(.{ .name = "f", .field_type = void_ptr_ty, .is_property = true }) == null);
    try std.testing.expect(lowering.objc().objcPropertyKind(.{ .name = "g", .field_type = void_ptr_ty, .is_property = true, .property_modifiers = &conflict_mods }) == null);
    try std.testing.expectEqual(@as(usize, 3), diagnostics.items.items.len);

    try std.testing.expect(lowering.objc().objcPropertyKind(.{ .name = "vc", .field_type = void_ptr_ty, .is_property = true, .property_modifiers = &copy_mods }) == .copy);
    try std.testing.expectEqual(@as(usize, 3), diagnostics.items.items.len);
}

// ── Pack projection name resolution ──────────────────────────────────

const errors = @import("../errors.zig");

fn typeKeyword(alloc: std.mem.Allocator, name: []const u8) *Node {
    const n = alloc.create(Node) catch unreachable;
    n.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .type_expr = .{ .name = name, .is_generic = false } } };
    return n;
}

fn protoMethod(name: []const u8) ast.ProtocolMethodDecl {
    return .{ .name = name, .name_span = .{ .start = 0, .end = 0 }, .params = &.{}, .param_names = &.{}, .return_type = null, .default_body = null };
}

test "pack projection: type-arg vs method namespace lookups" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // Wrap :: constraint(Target: Type) { wrap :: () -> Target; value :: () -> Target; }
    const type_kw = typeKeyword(alloc, "Type");
    defer alloc.destroy(type_kw);
    const type_params = [_]ast.StructTypeParam{.{ .name = "Target", .constraint = type_kw }};
    const methods = [_]ast.ProtocolMethodDecl{ protoMethod("wrap"), protoMethod("value") };
    const pd = ast.ProtocolDecl{ .name = "Wrap", .methods = &methods, .type_params = &type_params };
    lowering.registerProtocolDecl(&pd);

    // type-arg namespace
    try std.testing.expectEqual(@as(?u32, 0), lowering.lookupProtocolArg("Wrap", "Target"));
    try std.testing.expectEqual(@as(?u32, null), lowering.lookupProtocolArg("Wrap", "wrap"));
    try std.testing.expectEqual(@as(?u32, null), lowering.lookupProtocolArg("Nope", "Target"));

    // method (runtime-accessor) namespace
    try std.testing.expectEqual(@as(?u32, 0), lowering.lookupProtocolField("Wrap", "wrap"));
    try std.testing.expectEqual(@as(?u32, 1), lowering.lookupProtocolField("Wrap", "value"));
    try std.testing.expectEqual(@as(?u32, null), lowering.lookupProtocolField("Wrap", "Target"));
}

test "pack projection: position-driven resolution" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    const type_kw = typeKeyword(alloc, "Type");
    defer alloc.destroy(type_kw);
    const type_params = [_]ast.StructTypeParam{.{ .name = "Target", .constraint = type_kw }};
    const methods = [_]ast.ProtocolMethodDecl{protoMethod("wrap")};
    const pd = ast.ProtocolDecl{ .name = "Wrap", .methods = &methods, .type_params = &type_params };
    lowering.registerProtocolDecl(&pd);

    // type position consults type-args only
    try std.testing.expectEqual(Lowering.PackProjection{ .type_arg = 0 }, lowering.resolvePackProjection("Wrap", "Target", .type_position));
    try std.testing.expectEqual(Lowering.PackProjection.not_found, lowering.resolvePackProjection("Wrap", "wrap", .type_position));

    // value position consults methods only — no cross-namespace fallback
    try std.testing.expectEqual(Lowering.PackProjection{ .method = 0 }, lowering.resolvePackProjection("Wrap", "wrap", .value_position));
    try std.testing.expectEqual(Lowering.PackProjection.not_found, lowering.resolvePackProjection("Wrap", "Target", .value_position));
}

test "pack projection: same-name type-arg + method warns" {
    // Arena: DiagnosticList.addFmt allocates messages it never frees in deinit
    // (mixed ownership with borrowed literals) — an arena keeps the leak
    // checker clean without changing diagnostic semantics.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;

    // A protocol whose type-arg and method share the name `value`.
    const type_kw = typeKeyword(alloc, "Type");
    defer alloc.destroy(type_kw);
    const type_params = [_]ast.StructTypeParam{.{ .name = "value", .constraint = type_kw }};
    const methods = [_]ast.ProtocolMethodDecl{protoMethod("value")};
    const pd = ast.ProtocolDecl{ .name = "Shadowy", .methods = &methods, .type_params = &type_params };
    lowering.registerProtocolDecl(&pd);

    var warned = false;
    for (diags.items.items) |d| {
        if (d.level == .warn and std.mem.indexOf(u8, d.message, "type-arg and method both named 'value'") != null) warned = true;
    }
    try std.testing.expect(warned);

    // Position still resolves deterministically despite the shadow.
    try std.testing.expectEqual(Lowering.PackProjection{ .type_arg = 0 }, lowering.resolvePackProjection("Shadowy", "value", .type_position));
    try std.testing.expectEqual(Lowering.PackProjection{ .method = 0 }, lowering.resolvePackProjection("Shadowy", "value", .value_position));
}

test "a declaration reached twice keeps one function, and its name resolves to it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    const body = alloc.create(Node) catch unreachable;
    body.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .block = .{ .stmts = &.{} } } };
    const fd = ast.FnDecl{ .name = "connRead", .params = &.{}, .return_type = null, .body = body };
    lowering.program_index.registerFunction("connRead", &fd, null);

    // A module reached along two import paths is scanned once per path.
    lowering.declareFunction(&fd, "connRead");
    lowering.declareFunction(&fd, "connRead");

    try std.testing.expectEqual(lowering.declFuncId(&fd).?, lowering.resolveFuncByName("connRead").?);
    try std.testing.expectEqual(@as(usize, 1), module.functions.items.len);
}

test "converge inferred error sets: empty -> warning, raising -> converged set" {
    // The compile driver renders diagnostics only on failure, so the
    // empty-inferred warning is validated on the DiagnosticList directly —
    // the SCC's emission plus its set computation.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;

    // stub :: () -> ! { return; }   — bare `!`, never raises.
    const stub_rt = alloc.create(Node) catch unreachable;
    stub_rt.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .error_type_expr = .{} } };
    const stub_ret = alloc.create(Node) catch unreachable;
    stub_ret.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .return_expr = .{ .value = null } } };
    const stub_body = alloc.create(Node) catch unreachable;
    const stub_stmts: []const *Node = &.{stub_ret};
    stub_body.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .block = .{ .stmts = stub_stmts } } };
    const stub_fd = ast.FnDecl{ .name = "stub", .params = &.{}, .return_type = stub_rt, .body = stub_body };

    // raiser :: () -> ! { raise .Foo; }   — bare `!`, raises Foo.
    const r_rt = alloc.create(Node) catch unreachable;
    r_rt.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .error_type_expr = .{} } };
    const r_fa = alloc.create(Node) catch unreachable;
    r_fa.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .enum_literal = .{ .name = "Foo" } } };
    const r_raise = alloc.create(Node) catch unreachable;
    r_raise.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .raise_expr = .{ .tag = r_fa } } };
    const r_body = alloc.create(Node) catch unreachable;
    const r_stmts: []const *Node = &.{r_raise};
    r_body.* = .{ .span = .{ .start = 0, .end = 0 }, .data = .{ .block = .{ .stmts = r_stmts } } };
    const raiser_fd = ast.FnDecl{ .name = "raiser", .params = &.{}, .return_type = r_rt, .body = r_body };

    lowering.program_index.registerFunction("stub", &stub_fd, null);
    lowering.program_index.registerFunction("raiser", &raiser_fd, null);

    lowering.convergeInferredErrorSets();

    // raiser converges to {Foo} (non-empty); stub to ∅.
    try std.testing.expectEqual(@as(usize, 1), (lowering.inferredErrorSet(&raiser_fd) orelse unreachable).len);
    try std.testing.expectEqual(@as(usize, 0), (lowering.inferredErrorSet(&stub_fd) orelse unreachable).len);

    // The empty-set (stub) warns; the raising one does not.
    var stub_warned = false;
    var raiser_warned = false;
    for (diags.items.items) |d| {
        if (d.level != .warn) continue;
        if (std.mem.indexOf(u8, d.message, "stub") != null) stub_warned = true;
        if (std.mem.indexOf(u8, d.message, "raiser") != null) raiser_warned = true;
    }
    try std.testing.expect(stub_warned);
    try std.testing.expect(!raiser_warned);
}

test "noreturn typing: divergence shapes + if-else unification + block propagation" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    const mk = struct {
        fn node(a: std.mem.Allocator, data: ast.Node.Data) *Node {
            const n = a.create(Node) catch unreachable;
            n.* = .{ .span = .{ .start = 0, .end = 0 }, .data = data };
            return n;
        }
    };

    // return; / break; / continue; / raise .X  → noreturn
    const ret = mk.node(alloc, .{ .return_expr = .{ .value = null } });
    defer alloc.destroy(ret);
    const brk = mk.node(alloc, .{ .break_expr = {} });
    defer alloc.destroy(brk);
    const cont = mk.node(alloc, .{ .continue_expr = {} });
    defer alloc.destroy(cont);
    const fa = mk.node(alloc, .{ .enum_literal = .{ .name = "X" } });
    defer alloc.destroy(fa);
    const raise = mk.node(alloc, .{ .raise_expr = .{ .tag = fa } });
    defer alloc.destroy(raise);

    try std.testing.expectEqual(TypeId.noreturn, lowering.inferExprType(ret));
    try std.testing.expectEqual(TypeId.noreturn, lowering.inferExprType(brk));
    try std.testing.expectEqual(TypeId.noreturn, lowering.inferExprType(cont));
    try std.testing.expectEqual(TypeId.noreturn, lowering.inferExprType(raise));

    // Block whose last statement diverges → noreturn.
    const five = mk.node(alloc, .{ .int_literal = .{ .value = 5 } });
    defer alloc.destroy(five);
    const blk_stmts: []const *Node = &.{ five, ret };
    const blk = mk.node(alloc, .{ .block = .{ .stmts = blk_stmts, .produces_value = true } });
    defer alloc.destroy(blk);
    try std.testing.expectEqual(TypeId.noreturn, lowering.inferExprType(blk));

    // if-else with one diverging branch unifies to the other branch's type;
    // both diverging → noreturn.
    const lit = mk.node(alloc, .{ .int_literal = .{ .value = 1 } });
    defer alloc.destroy(lit);
    const then_div = mk.node(alloc, .{ .if_expr = .{ .condition = lit, .then_branch = ret, .else_branch = lit, .is_inline = false } });
    defer alloc.destroy(then_div);
    try std.testing.expectEqual(TypeId.i64, lowering.inferExprType(then_div)); // then diverges → else (i64)

    const else_div = mk.node(alloc, .{ .if_expr = .{ .condition = lit, .then_branch = lit, .else_branch = ret, .is_inline = false } });
    defer alloc.destroy(else_div);
    try std.testing.expectEqual(TypeId.i64, lowering.inferExprType(else_div)); // then is i64

    const both_div = mk.node(alloc, .{ .if_expr = .{ .condition = lit, .then_branch = ret, .else_branch = brk, .is_inline = false } });
    defer alloc.destroy(both_div);
    try std.testing.expectEqual(TypeId.noreturn, lowering.inferExprType(both_div));
}

// ── protocol-decl registration ───────────────────────────────────
// Lock `registerProtocolDecl`'s method-table output, consumed by protocol
// dispatch + impl planning. Public surface only (registerProtocolDecl +
// getProtocolInfo are pub). Arena: a non-parameterized protocol dupes its
// method infos via the module allocator and never frees them.

test "protocols: registerProtocolDecl builds the dispatch method table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    // Shape :: constraint { area :: () -> f64; scaled :: (factor: f64) -> Self; }
    const methods = [_]ast.ProtocolMethodDecl{
        .{ .name = "area", .name_span = .{ .start = 0, .end = 0 }, .params = &.{}, .param_names = &.{}, .return_type = typeKeyword(alloc, "f64"), .default_body = null },
        .{
            .name = "scaled",
            .name_span = .{ .start = 0, .end = 0 },
            .params = &[_]*Node{typeKeyword(alloc, "f64")},
            .param_names = &[_][]const u8{"factor"},
            .return_type = typeKeyword(alloc, "Self"),
            .default_body = null,
        },
    };
    const pd = ast.ProtocolDecl{ .name = "Shape", .methods = &methods };
    lowering.registerProtocolDecl(&pd);

    // getProtocolInfo resolves the registered protocol struct by type.
    const shape_ty = module.types.findByName(module.types.internString("Shape")).?;
    const info = lowering.getProtocolInfo(shape_ty).?;
    try std.testing.expectEqual(@as(usize, 2), info.methods.len);

    // area :: () -> f64 — no params (self excluded), concrete f64 return,
    // dispatchable (no `Self` past the receiver).
    try std.testing.expectEqualStrings("area", info.methods[0].name);
    try std.testing.expectEqual(@as(usize, 0), info.methods[0].param_types.len);
    try std.testing.expectEqual(TypeId.f64, info.methods[0].ret_type);
    try std.testing.expect(info.methods[0].dispatchable);
    try std.testing.expect(info.methods[0].self_param == null);

    // scaled :: (factor: f64) -> Self — one f64 param; the `Self` return is
    // encoded as `*void` and excludes the method from erased dispatch
    // (Era-2: no expressible type with Self unknown; return position →
    // self_param stays null).
    try std.testing.expectEqualStrings("scaled", info.methods[1].name);
    try std.testing.expectEqual(@as(usize, 1), info.methods[1].param_types.len);
    try std.testing.expectEqual(TypeId.f64, info.methods[1].param_types[0]);
    try std.testing.expect(!info.methods[1].dispatchable);
    try std.testing.expect(info.methods[1].self_param == null);
    try std.testing.expectEqual(module.types.ptrTo(.void), info.methods[1].ret_type);
}

// ── coercion planning ────────────────────────────────────────────
// Lock the one coercion-plan decision reachable via the public surface — the
// optional wrap/flatten rule. The lowerXX / coerceToType / coerceOrErase /
// buildProtocolErasure decisions are private + emission-bound; the `.ir`
// snapshots lock their behavior.

test "conversions: optionalOfFlattened wraps once, flattening a nested optional" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var l = Lowering.init(&module);

    const opt_i64 = module.types.optionalOf(.i64);
    // Wrap a non-optional: T -> ?T.
    try std.testing.expectEqual(opt_i64, l.optionalOfFlattened(.i64));
    // Wrap an already-optional FLATTENS: ?T -> ?T (the coercion never builds ??T).
    try std.testing.expectEqual(opt_i64, l.optionalOfFlattened(opt_i64));
    // Contrast: the plain wrap does NOT flatten — ?T -> ??T (distinct type).
    try std.testing.expect(module.types.optionalOf(opt_i64) != opt_i64);
}

test "lower: vectorLaneIndex maps swizzle components, colour aliases, rejects non-lanes" {
    // Positional swizzle components → lanes 0..3.
    try std.testing.expectEqual(@as(?u32, 0), Lowering.vectorLaneIndex("x"));
    try std.testing.expectEqual(@as(?u32, 1), Lowering.vectorLaneIndex("y"));
    try std.testing.expectEqual(@as(?u32, 2), Lowering.vectorLaneIndex("z"));
    try std.testing.expectEqual(@as(?u32, 3), Lowering.vectorLaneIndex("w"));
    // Colour aliases share the same lane indices.
    try std.testing.expectEqual(@as(?u32, 0), Lowering.vectorLaneIndex("r"));
    try std.testing.expectEqual(@as(?u32, 1), Lowering.vectorLaneIndex("g"));
    try std.testing.expectEqual(@as(?u32, 2), Lowering.vectorLaneIndex("b"));
    try std.testing.expectEqual(@as(?u32, 3), Lowering.vectorLaneIndex("a"));
    // Any non-lane field is rejected (null) so the read and write paths share
    // one rule — a non-lane store must not reach an .unresolved pointee that
    // panics at LLVM emission.
    try std.testing.expectEqual(@as(?u32, null), Lowering.vectorLaneIndex("q"));
    try std.testing.expectEqual(@as(?u32, null), Lowering.vectorLaneIndex("xy"));
    try std.testing.expectEqual(@as(?u32, null), Lowering.vectorLaneIndex("len"));
    try std.testing.expectEqual(@as(?u32, null), Lowering.vectorLaneIndex(""));
}

test "lower: parseSwizzle accepts multi-letter shuffles and rejects mixed sets" {
    const xy = Lowering.parseSwizzle("xy");
    try std.testing.expect(xy == .ok);
    try std.testing.expectEqual(@as(u8, 2), xy.ok.len);
    try std.testing.expectEqual(@as(u8, 0), xy.ok.lanes[0]);
    try std.testing.expectEqual(@as(u8, 1), xy.ok.lanes[1]);
    try std.testing.expect(!xy.ok.hasDuplicate());

    const yx = Lowering.parseSwizzle("yx");
    try std.testing.expect(yx == .ok);
    try std.testing.expectEqual(@as(u8, 1), yx.ok.lanes[0]);
    try std.testing.expectEqual(@as(u8, 0), yx.ok.lanes[1]);

    const rgba = Lowering.parseSwizzle("rgba");
    try std.testing.expect(rgba == .ok);
    try std.testing.expectEqual(@as(u8, 4), rgba.ok.len);
    try std.testing.expectEqual(@as(u8, 3), rgba.ok.lanes[3]);

    const xx = Lowering.parseSwizzle("xx");
    try std.testing.expect(xx == .ok);
    try std.testing.expect(xx.ok.hasDuplicate());
    try std.testing.expectEqual(@as(u32, 0), xx.ok.maxLane());

    try std.testing.expect(Lowering.parseSwizzle("xr") == .mixed);
    try std.testing.expect(Lowering.parseSwizzle("xyq") == .bad_letter);
    try std.testing.expect(Lowering.parseSwizzle("len") == .none);
    try std.testing.expect(Lowering.parseSwizzle("") == .none);
    try std.testing.expect(Lowering.parseSwizzle("xxxxxxxxxxxxxxxxx") == .too_long);
}

test "lower: assigning to a missing struct field emits field-not-found, no panic" {
    // Arena keeps the leak checker quiet — DiagnosticList.addFmt allocates
    // messages it never frees in deinit (mixed ownership with borrowed literals).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    // Register `Point :: struct { x: i64; }` so the struct literal resolves.
    const fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = module.types.internString("x"), .ty = .i64 },
    };
    _ = module.types.intern(.{ .@"struct" = .{ .name = module.types.internString("Point"), .fields = &fields } });

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: () { p := Point{ x = 1 }; p.q = 2; }  — `q` is not a field of Point.
    var x_val = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    const field_inits = [_]ast.StructFieldInit{.{ .name = "x", .value = &x_val }};
    var lit = Node{ .span = span, .data = .{ .struct_literal = .{ .struct_name = "Point", .field_inits = &field_inits } } };
    var decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "p", .name_span = span, .type_annotation = null, .value = &lit } } };

    var p_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "p" } } };
    var target = Node{ .span = span, .data = .{ .field_access = .{ .object = &p_ident, .field = "q" } } };
    var rhs = Node{ .span = span, .data = .{ .int_literal = .{ .value = 2 } } };
    var assign = Node{ .span = span, .data = .{ .assignment = .{ .target = &target, .op = .assign, .value = &rhs } } };

    const stmts = [_]*Node{ &decl, &assign };
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const fd = ast.FnDecl{ .name = "main", .params = &.{}, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.installRecovery();
    // An unresolved field target bails with the read path's field-not-found
    // diagnostic rather than storing through a pointer-to-`.unresolved`, which
    // panics at LLVM emission.
    lowering.lowerFunction(&fd, "main", false);

    var found = false;
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, "field 'q' not found on type 'Point'") != null) found = true;
    }
    try std.testing.expect(found);
}

test "lower: deref-assign struct literal typed from pointee, not fn return type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    // Register `T :: struct { x: i64; }` so the pointee resolves.
    const fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = module.types.internString("x"), .ty = .i64 },
    };
    _ = module.types.intern(.{ .@"struct" = .{ .name = module.types.internString("T"), .fields = &fields } });

    const span = ast.Span{ .start = 0, .end = 0 };

    // mk :: (p: *T) -> i64 { p.* = .{ x = 5 }; return 7; }
    var t_type = Node{ .span = span, .data = .{ .type_expr = .{ .name = "T", .is_generic = false } } };
    var ptr_t = Node{ .span = span, .data = .{ .pointer_type_expr = .{ .pointee_type = &t_type } } };
    var ret_type = Node{ .span = span, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };

    var p_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "p" } } };
    var target = Node{ .span = span, .data = .{ .deref_expr = .{ .operand = &p_ident } } };
    var five = Node{ .span = span, .data = .{ .int_literal = .{ .value = 5 } } };
    const field_inits = [_]ast.StructFieldInit{.{ .name = "x", .value = &five }};
    var lit = Node{ .span = span, .data = .{ .struct_literal = .{ .struct_name = null, .field_inits = &field_inits } } };
    var assign = Node{ .span = span, .data = .{ .assignment = .{ .target = &target, .op = .assign, .value = &lit } } };

    var seven = Node{ .span = span, .data = .{ .int_literal = .{ .value = 7 } } };
    var ret_stmt = Node{ .span = span, .data = .{ .return_expr = .{ .value = &seven } } };

    const stmts = [_]*Node{ &assign, &ret_stmt };
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const params: []const ast.Param = &.{.{ .name = "p", .name_span = span, .type_expr = &ptr_t }};
    const fd = ast.FnDecl{ .name = "mk", .params = params, .return_type = &ret_type, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    // The deref-LHS assign arm seeds target_type with the pointee type T, so
    // the anonymous literal takes T and lowering is diagnostic-free. Typing it
    // from the AMBIENT target_type — the fn's return type (i64) — would
    // diagnose "cannot assign 'target' of type 'T' with a value of type 'i64'".
    lowering.lowerFunction(&fd, "mk", false);

    for (diags.items.items) |d| {
        if (d.level == .err) {
            std.debug.print("unexpected error diagnostic: {s}\n", .{d.message});
            return error.TestUnexpectedResult;
        }
    }
}

test "lower: assignment to an undeclared identifier is diagnosed, '_' discard stays silent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: () { totl = 42; cnt += 1; _ = 3; }
    // `totl` / `cnt` exist nowhere (no local slot, no visible global), so each
    // emits an "unresolved ... in assignment" error instead of lowering the RHS
    // and DISCARDING the store; the `_ = expr` discard idiom stays
    // diagnostic-free.
    var totl_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "totl" } } };
    var forty_two = Node{ .span = span, .data = .{ .int_literal = .{ .value = 42 } } };
    var assign_plain = Node{ .span = span, .data = .{ .assignment = .{ .target = &totl_ident, .op = .assign, .value = &forty_two } } };

    var cnt_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "cnt" } } };
    var one = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    var assign_compound = Node{ .span = span, .data = .{ .assignment = .{ .target = &cnt_ident, .op = .add_assign, .value = &one } } };

    var underscore = Node{ .span = span, .data = .{ .identifier = .{ .name = "_" } } };
    var three = Node{ .span = span, .data = .{ .int_literal = .{ .value = 3 } } };
    var assign_discard = Node{ .span = span, .data = .{ .assignment = .{ .target = &underscore, .op = .assign, .value = &three } } };

    const stmts = [_]*Node{ &assign_plain, &assign_compound, &assign_discard };
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const fd = ast.FnDecl{ .name = "main", .params = &.{}, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.lowerFunction(&fd, "main", false);

    var found_plain = false;
    var found_compound = false;
    for (diags.items.items) |d| {
        if (d.level != .err) continue;
        if (std.mem.indexOf(u8, d.message, "unresolved 'totl' in assignment") != null) found_plain = true;
        if (std.mem.indexOf(u8, d.message, "unresolved 'cnt' in assignment") != null) found_compound = true;
        // `_ = 3;` must NOT be reported — it is the discard idiom.
        try std.testing.expect(std.mem.indexOf(u8, d.message, "'_'") == null);
    }
    try std.testing.expect(found_plain);
    try std.testing.expect(found_compound);
}

test "lower: multi-assign to an undeclared identifier is diagnosed, '_' discard stays silent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: () { totl, _ = 42, 3; }
    // `totl` exists nowhere — the ident-target arm of lowerMultiAssign
    // consults local scope, then globals, and emits an "unresolved ... in
    // assignment" error rather than DROPPING the store on lookup failure; the
    // `_` discard leg stays diagnostic-free.
    var totl_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "totl" } } };
    var underscore = Node{ .span = span, .data = .{ .identifier = .{ .name = "_" } } };
    var forty_two = Node{ .span = span, .data = .{ .int_literal = .{ .value = 42 } } };
    var three = Node{ .span = span, .data = .{ .int_literal = .{ .value = 3 } } };
    const targets = [_]*Node{ &totl_ident, &underscore };
    const values = [_]*Node{ &forty_two, &three };
    var multi = Node{ .span = span, .data = .{ .multi_assign = .{ .targets = &targets, .values = &values } } };

    const stmts = [_]*Node{&multi};
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const fd = ast.FnDecl{ .name = "main", .params = &.{}, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.lowerFunction(&fd, "main", false);

    var found_unresolved = false;
    for (diags.items.items) |d| {
        if (d.level != .err) continue;
        if (std.mem.indexOf(u8, d.message, "unresolved 'totl' in assignment") != null) found_unresolved = true;
        // The `_` leg must NOT be reported — it is the discard idiom.
        try std.testing.expect(std.mem.indexOf(u8, d.message, "'_'") == null);
    }
    try std.testing.expect(found_unresolved);
}

test "lower: multi-assign un-narrows its ident targets, unrelated names stay narrowed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: () {
    //     o : ?i64 = 5;  q : ?i64 = 6;  a := 0;
    //     if o != null and q != null {
    //         o, a = null, 1;    // multi-assign: must un-narrow 'o' only
    //         x := o + 1;        // stale-narrowed use → MUST diagnose
    //         y := q + 1;        // 'q' untouched, still narrowed → NO diagnostic
    //     }
    // }
    // lowerMultiAssign drops its IDENT targets from `self.narrowed` before any
    // RHS lowers (mirroring single-assign, which removes the target name at its
    // top) — 'o' diagnoses instead of reading a now-null optional as its
    // payload, and the unrelated 'q' keeps its narrowing.
    var i64_ty_o = Node{ .span = span, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    var opt_ty_o = Node{ .span = span, .data = .{ .optional_type_expr = .{ .inner_type = &i64_ty_o } } };
    var five = Node{ .span = span, .data = .{ .int_literal = .{ .value = 5 } } };
    var o_decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "o", .name_span = span, .type_annotation = &opt_ty_o, .value = &five } } };

    var i64_ty_q = Node{ .span = span, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    var opt_ty_q = Node{ .span = span, .data = .{ .optional_type_expr = .{ .inner_type = &i64_ty_q } } };
    var six = Node{ .span = span, .data = .{ .int_literal = .{ .value = 6 } } };
    var q_decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "q", .name_span = span, .type_annotation = &opt_ty_q, .value = &six } } };

    var zero = Node{ .span = span, .data = .{ .int_literal = .{ .value = 0 } } };
    var a_decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "a", .name_span = span, .type_annotation = null, .value = &zero } } };

    // condition: o != null and q != null
    var o_cond = Node{ .span = span, .data = .{ .identifier = .{ .name = "o" } } };
    var null_a = Node{ .span = span, .data = .null_literal };
    var o_neq = Node{ .span = span, .data = .{ .binary_op = .{ .op = .neq, .lhs = &o_cond, .rhs = &null_a } } };
    var q_cond = Node{ .span = span, .data = .{ .identifier = .{ .name = "q" } } };
    var null_b = Node{ .span = span, .data = .null_literal };
    var q_neq = Node{ .span = span, .data = .{ .binary_op = .{ .op = .neq, .lhs = &q_cond, .rhs = &null_b } } };
    var cond = Node{ .span = span, .data = .{ .binary_op = .{ .op = .and_op, .lhs = &o_neq, .rhs = &q_neq } } };

    // o, a = null, 1;
    var o_tgt = Node{ .span = span, .data = .{ .identifier = .{ .name = "o" } } };
    var a_tgt = Node{ .span = span, .data = .{ .identifier = .{ .name = "a" } } };
    var null_v = Node{ .span = span, .data = .null_literal };
    var one = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    const targets = [_]*Node{ &o_tgt, &a_tgt };
    const values = [_]*Node{ &null_v, &one };
    var multi = Node{ .span = span, .data = .{ .multi_assign = .{ .targets = &targets, .values = &values } } };

    // x := o + 1;  (stale-narrowed use — the o-span is what must diagnose)
    var o_use = Node{ .span = .{ .start = 1, .end = 2 }, .data = .{ .identifier = .{ .name = "o" } } };
    var one_x = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    var o_add = Node{ .span = span, .data = .{ .binary_op = .{ .op = .add, .lhs = &o_use, .rhs = &one_x } } };
    var x_decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "x", .name_span = span, .type_annotation = null, .value = &o_add } } };

    // y := q + 1;  (still narrowed — must stay diagnostic-free)
    var q_use = Node{ .span = span, .data = .{ .identifier = .{ .name = "q" } } };
    var one_y = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    var q_add = Node{ .span = span, .data = .{ .binary_op = .{ .op = .add, .lhs = &q_use, .rhs = &one_y } } };
    var y_decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "y", .name_span = span, .type_annotation = null, .value = &q_add } } };

    const then_stmts = [_]*Node{ &multi, &x_decl, &y_decl };
    var then_block = Node{ .span = span, .data = .{ .block = .{ .stmts = &then_stmts } } };
    var if_node = Node{ .span = span, .data = .{ .if_expr = .{ .condition = &cond, .then_branch = &then_block, .else_branch = null, .is_inline = false } } };

    const stmts = [_]*Node{ &o_decl, &q_decl, &a_decl, &if_node };
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const fd = ast.FnDecl{ .name = "main", .params = &.{}, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.lowerFunction(&fd, "main", false);

    // Exactly ONE optional-operand error, at the stale 'o' use (span 1..2).
    var err_count: usize = 0;
    for (diags.items.items) |d| {
        if (d.level != .err) continue;
        err_count += 1;
        try std.testing.expect(std.mem.indexOf(u8, d.message, "does not implicitly unwrap") != null);
        try std.testing.expectEqual(@as(u32, 1), (d.span orelse return error.TestUnexpectedResult).start);
    }
    try std.testing.expectEqual(@as(usize, 1), err_count);
}

test "lower: multi-assign to a GLOBAL array index stores in place via global_addr, not a value copy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // Register a mutable module global `g : [3]i64`. With no source file set,
    // `selectGlobalAuthor` returns `.untracked` and `resolveGlobalRef` serves
    // this registration directly.
    const arr_ty = module.types.intern(.{ .array = .{ .element = .i64, .length = 3 } });
    const gid = module.addGlobal(.{ .name = module.types.internString("g"), .ty = arr_ty });

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.program_index.put(.global, lowering.program_index.synthetic("g", null), "g", .{ .id = gid, .ty = arr_ty });

    // main :: () { a := 0; g[1], a = 77, 4; }
    // lowerMultiAssign's index arm takes the `is_array` branch —
    // `lowerExprAsPtr` → a `global_addr` — so the GEP+store target the global's
    // storage in place. Addressing the base with `lowerExpr` would `global_get`
    // the WHOLE array into a register and the write would land on that
    // throwaway copy.
    var zero = Node{ .span = span, .data = .{ .int_literal = .{ .value = 0 } } };
    var a_decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "a", .name_span = span, .type_annotation = null, .value = &zero } } };

    var g_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "g" } } };
    var one_idx = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    var g_index = Node{ .span = span, .data = .{ .index_expr = .{ .object = &g_ident, .index = &one_idx } } };
    var a_tgt = Node{ .span = span, .data = .{ .identifier = .{ .name = "a" } } };
    var seventy_seven = Node{ .span = span, .data = .{ .int_literal = .{ .value = 77 } } };
    var four = Node{ .span = span, .data = .{ .int_literal = .{ .value = 4 } } };
    const targets = [_]*Node{ &g_index, &a_tgt };
    const values = [_]*Node{ &seventy_seven, &four };
    var multi = Node{ .span = span, .data = .{ .multi_assign = .{ .targets = &targets, .values = &values } } };

    const stmts = [_]*Node{ &a_decl, &multi };
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const fd = ast.FnDecl{ .name = "main", .params = &.{}, .return_type = null, .body = &body };

    lowering.lowerFunction(&fd, "main", false);
    try std.testing.expect(!diags.hasErrors());

    // The array base must be addressed in place (`global_addr`), feeding an
    // `index_gep` whose result is `store`d — and the array must NOT be loaded
    // by value (`global_get` of `g`) for the store target.
    const main_fn = &module.functions.items[@intFromEnum(lowering.resolveFuncByName("main").?)];
    var saw_global_addr = false;
    var saw_index_gep = false;
    var saw_store = false;
    var saw_array_global_get = false;
    for (main_fn.blocks.items) |blk| {
        for (blk.insts.items) |ins| {
            switch (ins.op) {
                .global_addr => |g| if (g == gid) {
                    saw_global_addr = true;
                },
                .global_get => |g| if (g == gid) {
                    saw_array_global_get = true;
                },
                .index_gep => saw_index_gep = true,
                .store => saw_store = true,
                else => {},
            }
        }
    }
    try std.testing.expect(saw_global_addr);
    try std.testing.expect(saw_index_gep);
    try std.testing.expect(saw_store);
    // A `global_get` of the array itself would mean the store hit a value copy.
    try std.testing.expect(!saw_array_global_get);
}

test "lower: multi-assign to a missing struct field emits field-not-found, no corruption" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    // Register `Point :: struct { x: i64; }` so the struct literal resolves.
    const fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = module.types.internString("x"), .ty = .i64 },
    };
    _ = module.types.intern(.{ .@"struct" = .{ .name = module.types.internString("Point"), .fields = &fields } });

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: () { p := Point{ x = 1 }; y := 0; p.r, y = 3, 4; }  — `r` is not a field of Point.
    var x_val = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    const field_inits = [_]ast.StructFieldInit{.{ .name = "x", .value = &x_val }};
    var lit = Node{ .span = span, .data = .{ .struct_literal = .{ .struct_name = "Point", .field_inits = &field_inits } } };
    var decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "p", .name_span = span, .type_annotation = null, .value = &lit } } };

    var y_init = Node{ .span = span, .data = .{ .int_literal = .{ .value = 0 } } };
    var y_decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "y", .name_span = span, .type_annotation = null, .value = &y_init } } };

    var p_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "p" } } };
    var target0 = Node{ .span = span, .data = .{ .field_access = .{ .object = &p_ident, .field = "r" } } };
    var target1 = Node{ .span = span, .data = .{ .identifier = .{ .name = "y" } } };
    var v0 = Node{ .span = span, .data = .{ .int_literal = .{ .value = 3 } } };
    var v1 = Node{ .span = span, .data = .{ .int_literal = .{ .value = 4 } } };
    const targets = [_]*Node{ &target0, &target1 };
    const values = [_]*Node{ &v0, &v1 };
    var massign = Node{ .span = span, .data = .{ .multi_assign = .{ .targets = &targets, .values = &values } } };

    const stmts = [_]*Node{ &decl, &y_decl, &massign };
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const fd = ast.FnDecl{ .name = "main", .params = &.{}, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.installRecovery();
    // A field miss resolves the target via the shared fieldLvaluePtr and bails
    // with field-not-found, never defaulting to field_idx 0 / field_ty
    // .unresolved and storing into field 0 with no diagnostic.
    lowering.lowerFunction(&fd, "main", false);

    var found = false;
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, "field 'r' not found on type 'Point'") != null) found = true;
    }
    try std.testing.expect(found);
}

test "lower: shared resolver types a pointer-typed field GEP as *field_ty, not field_ty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // Register `S :: struct { p: *i64; }` — the field's own type is a pointer.
    const ptr_i64 = module.types.ptrTo(.i64);
    const fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = module.types.internString("p"), .ty = ptr_i64 },
    };
    _ = module.types.intern(.{ .@"struct" = .{ .name = module.types.internString("S"), .fields = &fields } });

    // mutate :: (s: *S, q: *i64) { d := 0; s.p, d = q, 1; }
    // The multi-assign target routes `s.p` through the shared fieldLvaluePtr
    // resolver, which types the GEP `*(*i64)` so emitStore stops at the field's
    // own pointer type. Typing it with the bare field value type (`*i64`) would
    // let emitStore unwrap one level to `i64` and coerceArg's closure
    // auto-promotion store a 16-byte struct over the 8-byte field, clobbering
    // the neighbour.
    var s_pointee = Node{ .span = span, .data = .{ .type_expr = .{ .name = "S", .is_generic = false } } };
    var s_ty = Node{ .span = span, .data = .{ .pointer_type_expr = .{ .pointee_type = &s_pointee } } };
    var q_pointee = Node{ .span = span, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    var q_ty = Node{ .span = span, .data = .{ .pointer_type_expr = .{ .pointee_type = &q_pointee } } };

    var d_init = Node{ .span = span, .data = .{ .int_literal = .{ .value = 0 } } };
    var d_decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "d", .name_span = span, .type_annotation = null, .value = &d_init } } };

    var s_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "s" } } };
    var target0 = Node{ .span = span, .data = .{ .field_access = .{ .object = &s_ident, .field = "p" } } };
    var target1 = Node{ .span = span, .data = .{ .identifier = .{ .name = "d" } } };
    var q_rhs = Node{ .span = span, .data = .{ .identifier = .{ .name = "q" } } };
    var v1 = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    const targets = [_]*Node{ &target0, &target1 };
    const values = [_]*Node{ &q_rhs, &v1 };
    var massign = Node{ .span = span, .data = .{ .multi_assign = .{ .targets = &targets, .values = &values } } };

    const stmts = [_]*Node{ &d_decl, &massign };
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const params = [_]ast.Param{
        .{ .name = "s", .name_span = span, .type_expr = &s_ty },
        .{ .name = "q", .name_span = span, .type_expr = &q_ty },
    };
    const fd = ast.FnDecl{ .name = "mutate", .params = &params, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.lowerFunction(&fd, "mutate", false);

    // The field-store GEP must be typed `*(*i64)`: its pointee is the field's
    // own type (`*i64`), not the field's pointee (`i64`).
    const func = module.getFunction(FuncId.fromIndex(0));
    var found = false;
    for (func.blocks.items) |blk| {
        for (blk.insts.items) |inst| {
            if (inst.op == .struct_gep) {
                const info = module.types.get(inst.ty);
                try std.testing.expect(info == .pointer);
                try std.testing.expectEqual(ptr_i64, info.pointer.pointee);
                found = true;
            }
        }
    }
    try std.testing.expect(found);
}

test "lower: reflectionArgIsType accepts spelled types, rejects plain values" {
    const alloc = std.testing.allocator;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var l = Lowering.init(&module);

    const span = ast.Span{ .start = 0, .end = 0 };
    const ty_node = Node{ .span = span, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    const int_node = Node{ .span = span, .data = .{ .int_literal = .{ .value = 6 } } };
    const float_node = Node{ .span = span, .data = .{ .float_literal = .{ .value = 1.5 } } };
    const bool_node = Node{ .span = span, .data = .{ .bool_literal = .{ .value = true } } };

    // A spelled type is a type → the introspection builtins accept it.
    try std.testing.expect(l.reflectionArgIsType(&ty_node));
    // Plain values are NOT types — these are exactly the arguments the
    // strict `$T: Type` guard rejects, before a builtin could
    // reinterpret the value as a TypeId index (`type_is_unsigned(6)` → true)
    // or size its `typeof` (`@sizeOf(true)` → 8).
    try std.testing.expect(!l.reflectionArgIsType(&int_node));
    try std.testing.expect(!l.reflectionArgIsType(&float_node));
    try std.testing.expect(!l.reflectionArgIsType(&bool_node));
}

var g_lower_test_threaded: ?std.Io.Threaded = null;
fn lowerTestIo() std.Io {
    if (g_lower_test_threaded == null) {
        g_lower_test_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    }
    return g_lower_test_threaded.?.io();
}

/// Count functions named `name` that carry a REAL body (promoted from the extern
/// stub: not `is_extern`, at least one basic block).
fn countRealBodies(module: *ir_mod.Module, name: []const u8) usize {
    var n: usize = 0;
    for (module.functions.items) |func| {
        if (!std.mem.eql(u8, module.types.getString(func.name), name)) continue;
        if (func.is_extern) continue;
        if (func.blocks.items.len == 0) continue;
        n += 1;
    }
    return n;
}

test "lower: shadowed same-name author gets its own FuncId + real body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = lowerTestIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.sx", .data = "greet :: () -> i64 { 1 }\nuse_greet :: () -> i64 { greet() }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.sx", .data = "greet :: () -> i64 { 2 }\n" });
    const main_src =
        \\@import "a.sx";
        \\@import "b.sx";
        \\main :: () -> i64 { use_greet() }
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = main_src });

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const absdir = dirbuf[0..dirlen];

    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    // Per-module visibility scopes + authored-function index, wired exactly as
    // `core.zig` does before `lowerRoot`.
    const table = &cache.declarations;

    const resolved_root = try alloc.create(Node);
    resolved_root.* = .{ .span = root.span, .data = .{ .root = .{ .decls = mod.decls } } };

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, main_source, main_path);
    var lowering = Lowering.init(&module);
    lowering.main_file = main_path;
    lowering.resolved_root = resolved_root;
    lowering.diagnostics = &diagnostics;
    lowering.program_index.import_graph = &import_graph;
    lowering.program_index.flat_import_graph = &flat_import_graph;
    lowering.program_index.decl_table = table;

    lowering.lowerRoot(resolved_root);
    try std.testing.expect(!diagnostics.hasErrors());

    // Before the identity-addressable pass: only the winner `greet` (a.sx) has
    // a real body, lowered because `main` calls it.
    try std.testing.expectEqual(@as(usize, 1), countRealBodies(&module, "greet"));

    // Identity-addressable pass: the shadowed author gets its OWN FuncId + body.
    lowering.lowerRetainedSameNameAuthors();
    try std.testing.expect(!diagnostics.hasErrors());

    // Both `greet` authors now carry distinct, real (non-extern) bodies, and the
    // two FuncIds are distinct.
    try std.testing.expectEqual(@as(usize, 2), countRealBodies(&module, "greet"));

    const name_id = module.types.internString("greet");
    var first: ?FuncId = null;
    var second: ?FuncId = null;
    for (module.functions.items, 0..) |func, i| {
        if (func.name != name_id) continue;
        if (func.is_extern or func.blocks.items.len == 0) continue;
        if (first == null) first = FuncId.fromIndex(@intCast(i)) else second = FuncId.fromIndex(@intCast(i));
    }
    try std.testing.expect(first != null and second != null);
    try std.testing.expect(first.? != second.?);

    const winner_fd = lowering.program_index.lookup(.function, "greet").?;
    const winner_fid = lowering.declFuncId(winner_fd);
    try std.testing.expect(winner_fid != null);
    // Round-trips to the first-wins winner FuncId (resolveFuncByName's pick).
    try std.testing.expectEqual(lowering.resolveFuncByName("greet").?, winner_fid.?);

    var shadow_fd: ?*const ast.FnDecl = null;
    for (table.environments.items) |env| {
        if (env.names.get("greet")) |id| {
            const ref = table.get(id).ref orelse continue;
            if (ref == .fn_decl and ref.fn_decl != winner_fd) shadow_fd = ref.fn_decl;
        }
    }
    try std.testing.expect(shadow_fd != null);
    const shadow_fid = lowering.declFuncId(shadow_fd.?);
    try std.testing.expect(shadow_fid != null);
    try std.testing.expect(shadow_fid.? != winner_fid.?);

    // THE bare-name selector routes per caller file over the author collector.
    // `main` flat-imports two `greet` authors and is its own author of
    // neither → a bare `greet()` from `main` is ambiguous. a.sx
    // authors the WINNER, so its bare `greet` resolves through the existing path
    // (`.none`). b.sx authors the SHADOW, so own-author-wins selects b.sx's
    // author — its `*FnDecl` + source, NOT first-wins. The selector does NOT
    // eagerly materialize: it returns the decl, and the FuncId still round-trips
    // to the shadow slot via the identity map (`fn_decl_fids`).
    // Imported modules are keyed by their CANONICAL path.
    const a_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/a.sx", .{absdir}));
    const b_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/b.sx", .{absdir}));
    try std.testing.expect(lowering.selectCallableAuthor("greet", lowering.environmentForSource(main_path).?, .all) == .ambiguous);
    try std.testing.expect(lowering.selectCallableAuthor("greet", lowering.environmentForSource(a_path).?, .all) == .none);
    switch (lowering.selectCallableAuthor("greet", lowering.environmentForSource(b_path).?, .all)) {
        .func => |sf| {
            try std.testing.expectEqual(shadow_fd.?, sf.decl);
            try std.testing.expectEqualStrings(b_path, sf.source);
            try std.testing.expect(sf.materialized == null);
            try std.testing.expectEqual(shadow_fid.?, lowering.declFuncId(sf.decl).?);
        },
        else => return error.TestUnexpectedResult,
    }
    // A name no module authors (and no flat import provides) never routes.
    try std.testing.expect(lowering.selectCallableAuthor("nonexistent", lowering.environmentForSource(b_path).?, .all) == .none);
}

// The scan populates the source-keyed caches partitioned by the registering
// decl's source. Two namespaced modules each author the SAME alias name `Color`
// AND the SAME const name `K`; the scan recurses into each namespace's decls
// (per-source). After lowering, the by-source maps hold TWO distinct entries
// under the two source keys (not last-wins), while the global maps stay
// single-keyed by name.
test "lower: scan populates source-keyed caches per declaring source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = lowerTestIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.sx", .data = "Color :: *u8;\nK :: 5;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.sx", .data = "Color :: *u16;\nK :: 7;\n" });
    const main_src =
        \\na :: @import "a.sx";
        \\nb :: @import "b.sx";
        \\main :: () -> i32 { 0 }
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = main_src });

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const absdir = dirbuf[0..dirlen];

    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    const table = &cache.declarations;

    const resolved_root = try alloc.create(Node);
    resolved_root.* = .{ .span = root.span, .data = .{ .root = .{ .decls = mod.decls } } };

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, main_source, main_path);
    var lowering = Lowering.init(&module);
    lowering.main_file = main_path;
    lowering.resolved_root = resolved_root;
    lowering.diagnostics = &diagnostics;
    lowering.program_index.import_graph = &import_graph;
    lowering.program_index.flat_import_graph = &flat_import_graph;
    lowering.program_index.decl_table = table;

    lowering.lowerRoot(resolved_root);
    try std.testing.expect(!diagnostics.hasErrors());

    // Imported modules are keyed by their CANONICAL path.
    const a_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/a.sx", .{absdir}));
    const b_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/b.sx", .{absdir}));
    const idx = &lowering.program_index;

    // SAME alias name `Color` lands a DISTINCT entry under each source key.
    const color_a = idx.lookupInEnvironment(.type_alias, idx.declarations().fileEnvironment(a_path), "Color").?;
    const color_b = idx.lookupInEnvironment(.type_alias, idx.declarations().fileEnvironment(b_path), "Color").?;
    try std.testing.expect(color_a != color_b); // *u8 vs *u16 — source-partitioned

    // SAME const name `K` lands a DISTINCT entry (distinct value node) per source.
    const k_a = idx.lookupInEnvironment(.module_const, idx.declarations().fileEnvironment(a_path), "K").?;
    const k_b = idx.lookupInEnvironment(.module_const, idx.declarations().fileEnvironment(b_path), "K").?;
    try std.testing.expect(k_a.value != k_b.value);

    // The global maps stay keyed by NAME alone — a hashmap key holds exactly
    // one value, so a same-name author is last-wins there (one entry for
    // `Color` / `K`), independent of the by-source writes.
    // The single global `Color` is one of the two source-keyed authors (not a
    // merged/duplicated value).
    const global_color = idx.lookup(.type_alias, "Color").?;
    try std.testing.expect(global_color == color_a or global_color == color_b);
    const global_k = idx.lookup(.module_const, "K").?;
    try std.testing.expect(global_k.value == k_a.value or global_k.value == k_b.value);
}

test "struct literal: non-aggregate target and uninferable untyped literal diagnose" {
    // Arena: DiagnosticList.addFmt allocates messages it never frees in deinit
    // (mixed ownership with borrowed literals) — an arena keeps the leak
    // checker clean without changing diagnostic semantics.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Untyped `.{ }` literals SELF-TYPE — targetless locals, global consts,
    // inferred returns, and array elements all mint anonymous structs, so only
    // only the non-aggregate arm (a bare literal against a NON-aggregate
    // annotation) diagnoses here.
    const src =
        \\main :: () {
        \\    x : i64 = .{ a = 1 };
        \\}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);

    // `.{ a = 1 }` against a scalar target and an untyped
    // `.{ 1, 2, 3 }` with no target must both be clean located
    // diagnostics from lowering, never an .unresolved that reaches the backend.
    try std.testing.expect(diagnostics.hasErrors());
    var saw_non_aggregate = false;
    for (diagnostics.items.items) |d| {
        if (d.level != .err) continue;
        if (std.mem.indexOf(u8, d.message, "cannot build a struct literal for non-struct type 'i64'") != null) saw_non_aggregate = true;
    }
    try std.testing.expect(saw_non_aggregate);
}

test "struct literal: untyped shapes SELF-TYPE — global const, inferred return, array element" {
    // Untyped `.{ }` literals self-type as anonymous structs — pass-1
    // inference mints the type — so each of these three shapes compiles with
    // NO diagnostic (corpus pin: 0865).
    const cases = [_][]const u8{
        \\K :: .{ 1, 2, 3 };
        \\main :: () { k := K; }
        \\
        ,
        \\f :: () { return .{ 1 }; }
        \\main :: () { f(); }
        \\
        ,
        \\main :: () { arr := .[ .{ 1 }, .{ 2 } ]; }
        \\
    };
    for (cases) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const source = try alloc.dupeZ(u8, src);
        var p = try parser.Parser.init(alloc, source);
        const root = p.parse() catch return error.ParseFailed;

        var module = ir_mod.Module.init(alloc);
        defer module.deinit();
        var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
        var lowering = Lowering.init(&module);
        lowering.diagnostics = &diagnostics;
        lowering.lowerRoot(root);

        try std.testing.expect(!diagnostics.hasErrors());
    }
}

test "lower: match on union subject (payload binding) is diagnosed, not .unresolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    // Register `Shape :: union { circle: i64; rect: i64; }` — a plain
    // union (no discriminant).
    const fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = module.types.internString("circle"), .ty = .i64 },
        .{ .name = module.types.internString("rect"), .ty = .i64 },
    };
    _ = module.types.intern(.{ .@"union" = .{ .name = module.types.internString("Shape"), .fields = &fields } });

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: (s: Shape) { r := match s { case .circle: |v| { } }; }
    var shape_type = Node{ .span = span, .data = .{ .type_expr = .{ .name = "Shape", .is_generic = false } } };
    var s_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "s" } } };
    var pat = Node{ .span = span, .data = .{ .enum_literal = .{ .name = "circle" } } };
    var arm_body = Node{ .span = span, .data = .{ .block = .{ .stmts = &.{} } } };
    const arms = [_]ast.MatchArm{
        .{ .pattern = &pat, .body = &arm_body, .is_break = false, .capture = "v" },
    };
    var match = Node{ .span = span, .data = .{ .match_expr = .{ .subject = &s_ident, .arms = &arms } } };
    var decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "r", .name_span = span, .type_annotation = null, .value = &match } } };

    const stmts = [_]*Node{&decl};
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const params: []const ast.Param = &.{.{ .name = "s", .name_span = span, .type_expr = &shape_type }};
    const fd = ast.FnDecl{ .name = "main", .params = params, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    // The subject-type gate subsumes the arm-level union rejection: the
    // whole match on a union subject is refused up front — binding or
    // not. Ungated, the capture's payload type leaks out as .unresolved and
    // panics at LLVM emission (declareFunction → toLLVMType).
    lowering.lowerFunction(&fd, "main", false);

    var found = false;
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, "cannot match on union 'Shape'") != null) found = true;
    }
    try std.testing.expect(found);
}

test "lower: match on union subject (no binding) is diagnosed, not invalid IR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    // Register `Shape :: union { circle: i64; rect: i64; }` — a plain
    // union (no discriminant).
    const fields = [_]ir_mod.types.TypeInfo.StructInfo.Field{
        .{ .name = module.types.internString("circle"), .ty = .i64 },
        .{ .name = module.types.internString("rect"), .ty = .i64 },
    };
    _ = module.types.intern(.{ .@"union" = .{ .name = module.types.internString("Shape"), .fields = &fields } });

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: (s: Shape) { r := match s { case .circle: { } case .rect: { } }; }
    // NO payload binding — slipping past the arm-level guard reaches the
    // backend as a switch on the raw union storage against `i0`
    // case constants (LLVM verifier failure, no diagnostic).
    var shape_type = Node{ .span = span, .data = .{ .type_expr = .{ .name = "Shape", .is_generic = false } } };
    var s_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "s" } } };
    var pat_a = Node{ .span = span, .data = .{ .enum_literal = .{ .name = "circle" } } };
    var pat_b = Node{ .span = span, .data = .{ .enum_literal = .{ .name = "rect" } } };
    var arm_body_a = Node{ .span = span, .data = .{ .block = .{ .stmts = &.{} } } };
    var arm_body_b = Node{ .span = span, .data = .{ .block = .{ .stmts = &.{} } } };
    const arms = [_]ast.MatchArm{
        .{ .pattern = &pat_a, .body = &arm_body_a, .is_break = false, .capture = null },
        .{ .pattern = &pat_b, .body = &arm_body_b, .is_break = false, .capture = null },
    };
    var match = Node{ .span = span, .data = .{ .match_expr = .{ .subject = &s_ident, .arms = &arms } } };
    var decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "r", .name_span = span, .type_annotation = null, .value = &match } } };

    const stmts = [_]*Node{&decl};
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const params: []const ast.Param = &.{.{ .name = "s", .name_span = span, .type_expr = &shape_type }};
    const fd = ast.FnDecl{ .name = "main", .params = params, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.lowerFunction(&fd, "main", false);

    var found = false;
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, "cannot match on union 'Shape'") != null) found = true;
    }
    try std.testing.expect(found);
}

test "lower: match on a string subject is diagnosed, not invalid IR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: (s: string) { r := match s { case "hi": { } }; }
    // Undiagnosed, this reaches the backend as `switch ptr` against integer
    // case constants (LLVM verifier failure). String subjects are
    // not matchable (specs §Pattern Matching: patterns are enum literals,
    // integer/bool literals, and type categories).
    var string_type = Node{ .span = span, .data = .{ .type_expr = .{ .name = "string", .is_generic = false } } };
    var s_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "s" } } };
    var pat = Node{ .span = span, .data = .{ .string_literal = .{ .raw = "hi" } } };
    var arm_body = Node{ .span = span, .data = .{ .block = .{ .stmts = &.{} } } };
    const arms = [_]ast.MatchArm{
        .{ .pattern = &pat, .body = &arm_body, .is_break = false, .capture = null },
    };
    var match = Node{ .span = span, .data = .{ .match_expr = .{ .subject = &s_ident, .arms = &arms } } };
    var decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "r", .name_span = span, .type_annotation = null, .value = &match } } };

    const stmts = [_]*Node{&decl};
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const params: []const ast.Param = &.{.{ .name = "s", .name_span = span, .type_expr = &string_type }};
    const fd = ast.FnDecl{ .name = "main", .params = params, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.lowerFunction(&fd, "main", false);

    var found = false;
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, "cannot match on 'string'") != null) found = true;
    }
    try std.testing.expect(found);
}

test "lower: match arms with incompatible result types are diagnosed, not a mixed-type phi" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: (s: i64) { r := match s { case 1: { 1 } case 2: { "hi" } }; }
    // The unification pass diagnoses the true mismatch at the offending arm.
    // Taking the FIRST decisive arm's type without unifying feeds the raw
    // string arm value to the merge phi — an LLVM verifier failure ("PHI node
    // operands are not the same type as the result!") with no diagnostic.
    var int_type = Node{ .span = span, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    var s_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "s" } } };
    var pat_a = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    var pat_b = Node{ .span = span, .data = .{ .int_literal = .{ .value = 2 } } };
    var val_a = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    var val_b = Node{ .span = span, .data = .{ .string_literal = .{ .raw = "hi" } } };
    const stmts_a = [_]*Node{&val_a};
    const stmts_b = [_]*Node{&val_b};
    var arm_body_a = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts_a, .produces_value = true } } };
    var arm_body_b = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts_b, .produces_value = true } } };
    const arms = [_]ast.MatchArm{
        .{ .pattern = &pat_a, .body = &arm_body_a, .is_break = false, .capture = null },
        .{ .pattern = &pat_b, .body = &arm_body_b, .is_break = false, .capture = null },
    };
    var match = Node{ .span = span, .data = .{ .match_expr = .{ .subject = &s_ident, .arms = &arms } } };
    var decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "r", .name_span = span, .type_annotation = null, .value = &match } } };

    const stmts = [_]*Node{&decl};
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const params: []const ast.Param = &.{.{ .name = "s", .name_span = span, .type_expr = &int_type }};
    const fd = ast.FnDecl{ .name = "main", .params = params, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.installRecovery();
    lowering.lowerFunction(&fd, "main", false);

    var found = false;
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, "match arms have incompatible types: 'i64' vs 'string'") != null) found = true;
    }
    try std.testing.expect(found);
}

test "lower: payload binding on a payload-less enum match is diagnosed, not .unresolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    // Register `Color :: enum { red; green; }` — a plain enum, no payloads.
    const variants = [_]ir_mod.types.TypeInfo.EnumInfo.Variant{
        .{ .name = module.types.internString("red") },
        .{ .name = module.types.internString("green") },
    };
    _ = module.types.intern(.{ .@"enum" = .{ .name = module.types.internString("Color"), .variants = &variants } });

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: (c: Color) { r := match c { case .red: |v| { } }; }
    var color_type = Node{ .span = span, .data = .{ .type_expr = .{ .name = "Color", .is_generic = false } } };
    var c_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "c" } } };
    var pat = Node{ .span = span, .data = .{ .enum_literal = .{ .name = "red" } } };
    var arm_body = Node{ .span = span, .data = .{ .block = .{ .stmts = &.{} } } };
    const arms = [_]ast.MatchArm{
        .{ .pattern = &pat, .body = &arm_body, .is_break = false, .capture = "v" },
    };
    var match = Node{ .span = span, .data = .{ .match_expr = .{ .subject = &c_ident, .arms = &arms } } };
    var decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "r", .name_span = span, .type_annotation = null, .value = &match } } };

    const stmts = [_]*Node{&decl};
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const params: []const ast.Param = &.{.{ .name = "c", .name_span = span, .type_expr = &color_type }};
    const fd = ast.FnDecl{ .name = "main", .params = params, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    // Pre-fold this leaked .unresolved through enum_payload just like the
    // union shape; the generic guard rejects any binding whose
    // payload type fails to resolve.
    lowering.lowerFunction(&fd, "main", false);

    var found = false;
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, "'red' carries no payload to bind") != null) found = true;
    }
    try std.testing.expect(found);
}

test "call: a local fn-pointer binding shadows a same-named top-level fn" {
    // An (importer's) module-scope fn named like a LOCAL
    // fn-pointer binding must never hijack the call — nor may the
    // non-transitive visibility gate reject it. Call-position resolution
    // honors the lexical scope first, matching value-position resolution
    // (call.zig `callableLocalShadow`).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\h :: (x: i64) -> i64 { return x + 1; }
        \\target :: (x: i64) -> i64 { return x + 2; }
        \\main :: () {
        \\    h : (x: i64) -> i64 = target;
        \\    r := h(3);
        \\    _ := r;
        \\}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);

    try std.testing.expect(!diagnostics.hasErrors());

    // The call inside `main` must dispatch INDIRECTLY through the local
    // binding — never as a direct `.call` of the top-level `h`'s FuncId.
    const h_fid = lowering.resolveFuncByName("h").?;
    const main_fid = lowering.resolveFuncByName("main").?;
    const main_fn = &module.functions.items[@intFromEnum(main_fid)];
    var saw_indirect = false;
    for (main_fn.blocks.items) |blk| {
        for (blk.insts.items) |inst| {
            switch (inst.op) {
                .call_indirect => saw_indirect = true,
                .call => |c| try std.testing.expect(c.callee != h_fid),
                else => {},
            }
        }
    }
    try std.testing.expect(saw_indirect);
}

test "a guard-narrowed method receiver addresses the optional payload with its declared pointer type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = try alloc.dupeZ(u8,
        \\Box :: struct {
        \\    value: i64;
        \\    bump :: (self: *Box) { self.value += 1; }
        \\}
        \\main :: () -> i64 {
        \\    b: ?Box = Box{ value = 40 };
        \\    if b == null { return 0; }
        \\    b.bump();
        \\    b.value
        \\}
        \\
    );
    var p = try parser.Parser.init(alloc, source);
    const root = try p.parse();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const main_id = lowering.resolveFuncByName("main").?;
    const bump_id = lowering.resolveFuncByName("Box.bump").?;
    const bump = module.getFunction(bump_id);
    const receiver_index: usize = if (bump.has_implicit_ctx) 1 else 0;
    lowering.builder.restoreCursor(.{ .func = main_id });
    var found = false;
    for (module.getFunction(main_id).blocks.items) |block| {
        for (block.insts.items) |inst| {
            if (inst.op != .call or inst.op.call.callee != bump_id) continue;
            const receiver = inst.op.call.args[receiver_index];
            try std.testing.expectEqual(bump.params[receiver_index].ty, lowering.builder.getRefType(receiver));
            const address = lowering.builder.getRefOp(receiver).?;
            try std.testing.expect(address == .struct_gep);
            try std.testing.expectEqual(@as(u32, 0), address.struct_gep.field_index);
            const storage = lowering.builder.getRefOp(address.struct_gep.base).?;
            try std.testing.expect(storage == .alloca);
            try std.testing.expectEqual(storage.alloca.ty, address.struct_gep.base_type.?);
            try std.testing.expect(module.types.get(storage.alloca.ty) == .optional);
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "a function lowered again keeps its body, and each of its refs answers its own type and op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = try alloc.dupeZ(u8,
        \\pick :: (x: i64) -> i64 {
        \\    if x > 2 { return x * 3; }
        \\    y : f64 = 1.5;
        \\    if y > 1.0 { return x + 1; }
        \\    x
        \\}
        \\main :: () -> i64 { pick(4) }
        \\
    );
    var p = try parser.Parser.init(alloc, source);
    const root = try p.parse();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const pick_id = lowering.resolveFuncByName("pick").?;
    const pick_fd = for (root.data.root.decls) |node| {
        if (node.data == .fn_decl and std.mem.eql(u8, node.data.fn_decl.name, "pick")) break &node.data.fn_decl;
    } else return error.TestUnexpectedResult;
    const blocks = module.getFunction(pick_id).blocks.items.len;
    try std.testing.expect(blocks > 1);

    lowering.lowerFunctionBodyInto(pick_fd, pick_id, "pick");
    const pick = module.getFunction(pick_id);
    try std.testing.expectEqual(blocks, pick.blocks.items.len);

    // Each block was entered once, so its `first_ref` still names its first
    // instruction and the blocks' ranges cover every instruction ref once.
    var refs = pick.params.len;
    for (pick.blocks.items) |block| refs += block.insts.items.len;
    var seen = try alloc.alloc(bool, refs);
    @memset(seen, false);
    for (pick.blocks.items) |block| {
        for (0..block.insts.items.len) |i| {
            const ref = block.first_ref + i;
            try std.testing.expect(ref >= pick.params.len and !seen[ref]);
            seen[ref] = true;
        }
    }
    for (seen[pick.params.len..]) |s| try std.testing.expect(s);

    lowering.builder.restoreCursor(.{ .func = pick_id });
    for (pick.blocks.items) |block| {
        for (block.insts.items, 0..) |instruction, i| {
            const ref = Ref.fromIndex(block.first_ref + @as(u32, @intCast(i)));
            try std.testing.expectEqual(instruction.ty, lowering.builder.getRefType(ref));
            try std.testing.expect(std.meta.eql(instruction.op, lowering.builder.getRefOp(ref).?));
        }
    }
}

test "a dot-call to a by-address generic ufcs function never reads its receiver as a value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = try alloc.dupeZ(u8,
        \\B :: struct { v: i64; }
        \\H :: struct { pad: i64; b: B; }
        \\gua :: ufcs (c: *$T, x: i64) -> i64 { c.v + x }
        \\run :: (h: *H) -> i64 { h.b.gua(2) }
        \\main :: () -> i64 {
        \\    h := H{ pad = 0, b = B{ v = 5 } };
        \\    run(*h)
        \\}
        \\
    );
    var p = try parser.Parser.init(alloc, source);
    const root = try p.parse();
    var table = imports.DeclTable.init(alloc);
    const file = try table.internEnvironment("test.sx", &.{});
    for (root.data.root.decls) |decl| try std.testing.expect(try table.claim(file, decl));
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.main_file = "test.sx";
    lowering.program_index.decl_table = &table;
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const b_ty = module.types.findByName(module.types.internString("B")).?;
    var called = false;
    for (module.getFunction(lowering.resolveFuncByName("run").?).blocks.items) |block| {
        for (block.insts.items) |inst| {
            try std.testing.expect(inst.ty != b_ty);
            if (inst.op == .call) called = true;
        }
    }
    try std.testing.expect(called);
}

test "scope: lookupNearest resolves by depth across both local namespaces" {
    // `lookup` / `lookupFn` each walk the WHOLE chain of one namespace, so
    // neither can say which declaration is nearest when a value binding and
    // a nested local fn share a name at different depths. `lookupNearest`
    // walks once, consulting both tables per level — innermost wins.
    const lower_mod = @import("lower.zig");
    const Scope = lower_mod.Scope;
    const alloc = std.testing.allocator;
    var next_binding_id: u64 = 0;

    var outer = Scope.init(alloc, null, &next_binding_id);
    defer outer.deinit();
    var inner = Scope.init(alloc, &outer, &next_binding_id);
    defer inner.deinit();

    // Direction A: outer VAR, inner nested FN — the fn is nearest.
    outer.put("h", .{ .ref = Ref.none, .ty = .i64, .is_alloca = false });
    inner.fn_names.put("h", "h__mangled") catch unreachable;
    {
        const near = inner.lookupNearest("h").?;
        try std.testing.expect(near == .local_fn);
        try std.testing.expectEqualStrings("h__mangled", near.local_fn);
        // From the OUTER scope the var is the only (and nearest) decl.
        try std.testing.expect(outer.lookupNearest("h").? == .binding);
    }

    // Direction B: outer nested FN, inner VAR — the var is nearest.
    outer.fn_names.put("g", "g__mangled") catch unreachable;
    inner.put("g", .{ .ref = Ref.none, .ty = .i64, .is_alloca = false });
    {
        const near = inner.lookupNearest("g").?;
        try std.testing.expect(near == .binding);
        try std.testing.expect(outer.lookupNearest("g").? == .local_fn);
    }

    try std.testing.expect(inner.lookupNearest("absent") == null);
}

test "scope: lookupBoundary flags a value binding reached across a nested-fn boundary" {
    // A static nested `::` fn's body scope keeps its parent chain (so sibling
    // fns + comptime consts still resolve) and sets `boundary = .nested_fn`. A
    // plain VALUE binding found by crossing that boundary is an enclosing local
    // the static fn has no env to reach — `crossed` reports it so the
    // identifier site diagnoses instead of emitting the enclosing frame's dead
    // Ref (the miscompile: undef read, exit 0, no diagnostic).
    const lower_mod = @import("lower.zig");
    const Scope = lower_mod.Scope;
    const alloc = std.testing.allocator;
    var next_binding_id: u64 = 0;

    // enclosing (a fn body / block) — holds the local `x`.
    var enclosing = Scope.init(alloc, null, &next_binding_id);
    defer enclosing.deinit();
    enclosing.put("x", .{ .ref = Ref.none, .ty = .i64, .is_alloca = true });

    // the nested static fn's body scope — parent chain kept, boundary flagged.
    var nested = Scope.init(alloc, &enclosing, &next_binding_id);
    nested.boundary = .nested_fn;
    defer nested.deinit();

    // `x` is reachable only by crossing the boundary → reject.
    const crossed = nested.lookupBoundary("x");
    try std.testing.expect(crossed.binding != null);
    try std.testing.expectEqual(Scope.Boundary.nested_fn, crossed.crossed);

    // The nested fn's OWN local resolves without crossing → accept.
    nested.put("z", .{ .ref = Ref.none, .ty = .i64, .is_alloca = true });
    const own = nested.lookupBoundary("z");
    try std.testing.expect(own.binding != null);
    try std.testing.expectEqual(Scope.Boundary.none, own.crossed);

    // From the enclosing scope itself (no boundary above `x`) → a normal hit.
    const direct = enclosing.lookupBoundary("x");
    try std.testing.expect(direct.binding != null);
    try std.testing.expectEqual(Scope.Boundary.none, direct.crossed);

    // An absent name is a plain miss, never a boundary error.
    const miss = nested.lookupBoundary("absent");
    try std.testing.expect(miss.binding == null);
    try std.testing.expectEqual(Scope.Boundary.none, miss.crossed);

    // A lambda body's scope seals the plain lookups: `x` is invisible to
    // `lookup`, and `lookupBoundary` names the boundary that hid it so the
    // diagnostic can name the env field to write.
    var lam = Scope.init(alloc, &enclosing, &next_binding_id);
    lam.boundary = .lambda;
    defer lam.deinit();
    try std.testing.expect(lam.lookup("x") == null);
    try std.testing.expect(lam.lookupNearest("x") == null);
    const sealed = lam.lookupBoundary("x");
    try std.testing.expect(sealed.binding != null);
    try std.testing.expectEqual(Scope.Boundary.lambda, sealed.crossed);
}

test "lower: getExprAlloca diagnoses + returns null across a nested-fn boundary, resolves same-function allocas" {
    // getExprAlloca is the storage resolver behind the indexed-read fast path
    // and the lvalue helpers. Handing a nested static fn the ENCLOSING
    // function's alloca Ref yields a Ref that is dead in this function's SSA
    // context (segfault / Bus error), so across the boundary it diagnoses and
    // returns null (callers fall to their boundary-guarded lowering paths); a
    // SAME-function alloca resolves with no diagnostic.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;

    const lower_mod = @import("lower.zig");
    const Scope = lower_mod.Scope;
    const span = ast.Span{ .start = 0, .end = 0 };

    // A live function context so the diagnostic's placeholder emit has a block.
    _ = lowering.builder.beginFunction(module.types.internString("t"), &.{}, .void);
    const entry = lowering.builder.appendBlock(module.types.internString("entry"), &.{});
    lowering.builder.switchToBlock(entry);

    // enclosing fn scope holds alloca `x`; nested static fn scope is flagged.
    var enclosing = Scope.init(alloc, null, &lowering.next_binding_id);
    defer enclosing.deinit();
    const x_slot = lowering.builder.alloca(.i64);
    enclosing.put("x", .{ .ref = x_slot, .ty = .i64, .is_alloca = true });
    var nested = Scope.init(alloc, &enclosing, &lowering.next_binding_id);
    nested.boundary = .nested_fn;
    defer nested.deinit();
    lowering.scope = &nested;

    var x_node = Node{ .span = span, .data = .{ .identifier = .{ .name = "x" } } };

    // Crossed: null + exactly one enclosing-local diagnostic.
    try std.testing.expect(lowering.getExprAlloca(&x_node) == null);
    var count: usize = 0;
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, "cannot reference the enclosing local 'x'") != null) count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);

    // Same-function alloca (`z` in the nested scope itself): resolves, silent.
    const z_slot = lowering.builder.alloca(.i64);
    nested.put("z", .{ .ref = z_slot, .ty = .i64, .is_alloca = true });
    var z_node = Node{ .span = span, .data = .{ .identifier = .{ .name = "z" } } };
    try std.testing.expectEqual(z_slot, lowering.getExprAlloca(&z_node).?);
    try std.testing.expectEqual(diags.items.items.len, @as(usize, 1)); // no new diagnostics

    // From the ENCLOSING scope itself `x` resolves normally (no boundary above it).
    lowering.scope = &enclosing;
    try std.testing.expectEqual(x_slot, lowering.getExprAlloca(&x_node).?);
    try std.testing.expectEqual(diags.items.items.len, @as(usize, 1));
}

test "capture: a scope binding shadowing a fn name resolves to .binding, not skipped" {
    // The decision `collectCaptures` makes: at a closure-creation site, a
    // local/param that shadows a global fn name must be CAPTURED (a `.binding`
    // result), never skipped as a "function name". Consulting the program-wide
    // fn table first drops such a local, and the closure body then reads/writes
    // garbage. `lookupNearest` is the single source of
    // truth: `.binding` → capture, `.local_fn`/null → fall through to the
    // fn/type-name skip. A nested local fn (`.local_fn`) is a callable, not a
    // capturable value, so it is correctly NOT captured.
    const lower_mod = @import("lower.zig");
    const Scope = lower_mod.Scope;
    const alloc = std.testing.allocator;
    var next_binding_id: u64 = 0;

    var scope = Scope.init(alloc, null, &next_binding_id);
    defer scope.deinit();

    // A value binding named exactly like the (hypothetical) global fn `out`.
    scope.put("out", .{ .ref = Ref.none, .ty = .i64, .is_alloca = true });
    const shadow = scope.lookupNearest("out").?;
    try std.testing.expect(shadow == .binding); // → captured

    // A nested local fn named `helper` is a callable, resolves as `.local_fn`
    // → the capture path leaves it to dispatch, does not place it in the env.
    scope.fn_names.put("helper", "helper__mangled") catch unreachable;
    try std.testing.expect(scope.lookupNearest("helper").? == .local_fn);

    // A name with NO scope binding at all → null → the fn/type-name skip runs.
    try std.testing.expect(scope.lookupNearest("print") == null);
}

test "lower: indexing a scalar pointer diagnoses in write and address-of positions, no unresolved GEP" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // f :: (pc: *i64) { pc[0] = 7; q := @pc[0]; }
    // A bare `*T` is not indexable (specs.md, Pointer Types) — both the WRITE
    // (`pc[0] = 7`) and ADDRESS-OF (`@pc[0]`) index paths must diagnose. The
    // READ path has its own guard; unguarded, these two arms emit
    // an `index_gep` typed `ptrTo(.unresolved)` that panics at LLVM emission
    // ("unresolved type reached LLVM emission").
    var i64_type = Node{ .span = span, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    var ptr_i64 = Node{ .span = span, .data = .{ .pointer_type_expr = .{ .pointee_type = &i64_type } } };

    var pc1 = Node{ .span = span, .data = .{ .identifier = .{ .name = "pc" } } };
    var zero1 = Node{ .span = span, .data = .{ .int_literal = .{ .value = 0 } } };
    var target = Node{ .span = span, .data = .{ .index_expr = .{ .object = &pc1, .index = &zero1 } } };
    var seven = Node{ .span = span, .data = .{ .int_literal = .{ .value = 7 } } };
    var assign = Node{ .span = span, .data = .{ .assignment = .{ .target = &target, .op = .assign, .value = &seven } } };

    const span2 = ast.Span{ .start = 9, .end = 9 };
    var pc2 = Node{ .span = span2, .data = .{ .identifier = .{ .name = "pc" } } };
    var zero2 = Node{ .span = span2, .data = .{ .int_literal = .{ .value = 0 } } };
    var idx2 = Node{ .span = span2, .data = .{ .index_expr = .{ .object = &pc2, .index = &zero2 } } };
    var addr = Node{ .span = span, .data = .{ .unary_op = .{ .op = .address_of, .operand = &idx2 } } };
    var qdecl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "q", .name_span = span, .type_annotation = null, .value = &addr } } };

    const stmts = [_]*Node{ &assign, &qdecl };
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const params: []const ast.Param = &.{.{ .name = "pc", .name_span = span, .type_expr = &ptr_i64 }};
    const fd = ast.FnDecl{ .name = "f", .params = params, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.lowerFunction(&fd, "f", false);

    // One "cannot index a value of type '*i64'" diagnostic per bad position.
    // (The two statements carry DISTINCT spans — the diagnostic list
    // deduplicates identical message+span pairs.)
    var count: usize = 0;
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, "cannot index a value of type '*i64'") != null) count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "pack spread: expandSpreadArgNodes expands a pack-name spread into index nodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    const span = ast.Span{ .start = 0, .end = 0 };
    var ppc = std.StringHashMap(u32).init(alloc);
    try ppc.put("args", 2);
    lowering.pack_param_count = ppc;

    var pack_id = Node{ .span = span, .data = .{ .identifier = .{ .name = "args" } } };
    var spread = Node{ .span = span, .data = .{ .spread_expr = .{ .operand = &pack_id } } };
    var fixed = Node{ .span = span, .data = .{ .int_literal = .{ .value = 7 } } };
    const call_args = [_]*Node{ &fixed, &spread };

    const expanded = lowering.expandSpreadArgNodes(&call_args) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), expanded.len);
    // fixed arg passes through untouched
    try std.testing.expect(expanded[0] == &fixed);
    // the spread becomes args[0], args[1] index nodes — no spread node survives
    for (expanded[1..], 0..) |n, i| {
        try std.testing.expect(n.data == .index_expr);
        const ie = n.data.index_expr;
        try std.testing.expect(ie.object.data == .identifier);
        try std.testing.expectEqualStrings("args", ie.object.data.identifier.name);
        try std.testing.expect(ie.index.data == .int_literal);
        try std.testing.expectEqual(@as(i64, @intCast(i)), ie.index.data.int_literal.value);
    }
}

test "pack spread: expandSpreadArgNodes returns null when nothing expands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);

    const span = ast.Span{ .start = 0, .end = 0 };
    // no spread at all
    var fixed = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    const plain = [_]*Node{&fixed};
    try std.testing.expect(lowering.expandSpreadArgNodes(&plain) == null);

    // a spread whose operand is not a pack / tuple / array (unknown scalar
    // literal operand) stays put — null keeps the caller on the diagnostic path
    var scalar = Node{ .span = span, .data = .{ .int_literal = .{ .value = 5 } } };
    var spread = Node{ .span = span, .data = .{ .spread_expr = .{ .operand = &scalar } } };
    const unexp = [_]*Node{&spread};
    try std.testing.expect(lowering.expandSpreadArgNodes(&unexp) == null);
}

test "lower: closure-value call with wrong arity is diagnosed, extras not silently dropped" {
    // Arena keeps the leak checker quiet — DiagnosticList.addFmt allocates
    // messages it never frees in deinit (mixed ownership with borrowed literals).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // f :: (cb: Closure(i64) -> i64) { cb(1, 2); }  — one param, two args.
    var i64_param = Node{ .span = span, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    var i64_ret = Node{ .span = span, .data = .{ .type_expr = .{ .name = "i64", .is_generic = false } } };
    const cb_params = [_]*Node{&i64_param};
    var cb_type = Node{ .span = span, .data = .{ .closure_type_expr = .{ .param_types = &cb_params, .return_type = &i64_ret } } };

    var cb_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "cb" } } };
    var one = Node{ .span = span, .data = .{ .int_literal = .{ .value = 1 } } };
    var two = Node{ .span = span, .data = .{ .int_literal = .{ .value = 2 } } };
    const call_args = [_]*Node{ &one, &two };
    var call = Node{ .span = span, .data = .{ .call = .{ .callee = &cb_ident, .args = &call_args } } };

    const stmts = [_]*Node{&call};
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const params: []const ast.Param = &.{.{ .name = "cb", .name_span = span, .type_expr = &cb_type }};
    const fd = ast.FnDecl{ .name = "f", .params = params, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.installRecovery();
    // The closure-value call path arity-checks like a top-level fn call;
    // without it an extra arg is silently dropped and a missing one reads
    // garbage.
    lowering.lowerFunction(&fd, "f", false);

    var found = false;
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, "'cb' expects 1 argument, but 2 were given") != null) found = true;
    }
    try std.testing.expect(found);
}

test "type alias: named-product alias registers the structural struct TypeId" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\NT :: struct { a: i64; b: bool };
        \\main :: () {}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const nt = module.types.findByName(module.types.internString("NT")).?;
    const nt_info = module.types.get(nt);
    try std.testing.expect(nt_info == .@"struct");
    try std.testing.expectEqual(@as(usize, 2), nt_info.@"struct".fields.len);
    try std.testing.expectEqual(TypeId.i64, nt_info.@"struct".fields[0].ty);
    try std.testing.expectEqual(TypeId.bool, nt_info.@"struct".fields[1].ty);
    try std.testing.expectEqualStrings("a", module.types.getString(nt_info.@"struct".fields[0].name));
    try std.testing.expectEqualStrings("b", module.types.getString(nt_info.@"struct".fields[1].name));
}

test "`@volatileLoad` / `@volatileStore` reach the volatile ops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\main :: () {
        \\    slot: i64 = 1;
        \\    v := @volatileLoad(i64, *slot);
        \\    @volatileStore(i64, *slot, v + 1);
        \\}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const main_fn = &module.functions.items[@intFromEnum(lowering.resolveFuncByName("main").?)];
    var loads: usize = 0;
    var stores: usize = 0;
    for (main_fn.blocks.items) |blk| {
        for (blk.insts.items) |ins| {
            switch (ins.op) {
                .volatile_load => |u| {
                    _ = u;
                    loads += 1;
                    try std.testing.expectEqual(TypeId.i64, ins.ty);
                },
                .volatile_store => |s| {
                    stores += 1;
                    try std.testing.expectEqual(TypeId.i64, s.val_ty);
                },
                else => {},
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), loads);
    try std.testing.expectEqual(@as(usize, 1), stores);
}

test "a narrower signed value reaches `@volatileStore` sign-extended" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\main :: () {
        \\    slot: i64 = 0;
        \\    narrow: i32 = -1;
        \\    @volatileStore(i64, *slot, narrow);
        \\}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const main_fn = &module.functions.items[@intFromEnum(lowering.resolveFuncByName("main").?)];
    var stored: ?Ref = null;
    for (main_fn.blocks.items) |blk| {
        for (blk.insts.items) |ins| {
            if (ins.op == .volatile_store) {
                try std.testing.expectEqual(TypeId.i64, ins.op.volatile_store.val_ty);
                stored = ins.op.volatile_store.val;
            }
        }
    }
    const val = stored orelse return error.NoVolatileStore;

    // The i32→i64 conversion is an IR `widen`, which carries the source type
    // and so extends by sign. Only a conversion in IR knows that; the backend's
    // store path sees one untyped value.
    const def = defOf(main_fn, val) orelse return error.StoredValueHasNoDefinition;
    try std.testing.expect(def.op == .widen);
    try std.testing.expectEqual(TypeId.i32, def.op.widen.from);
    try std.testing.expectEqual(TypeId.i64, def.op.widen.to);
}

/// The instruction that defined `ref`, found by the block ref ranges. Null for a
/// function parameter or a ref outside `f`.
fn defOf(f: *const ir_mod.Function, ref: Ref) ?ir_mod.Inst {
    const idx = ref.index();
    if (idx < f.params.len) return null;
    for (f.blocks.items) |blk| {
        const count: u32 = @intCast(blk.insts.items.len);
        if (idx >= blk.first_ref and idx < blk.first_ref + count) return blk.insts.items[idx - blk.first_ref];
    }
    return null;
}

test "the unprefixed spelling is an ordinary call, not a volatile access" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // `volatile_load` without the `@` names nothing the compiler owns, so a
    // user function may carry it and must lower as itself.
    const src =
        \\volatile_load :: (n: i64) -> i64 { return n; }
        \\main :: () {
        \\    v := volatile_load(7);
        \\}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const main_fn = &module.functions.items[@intFromEnum(lowering.resolveFuncByName("main").?)];
    for (main_fn.blocks.items) |blk| {
        for (blk.insts.items) |ins| {
            try std.testing.expect(ins.op != .volatile_load);
            try std.testing.expect(ins.op != .volatile_store);
        }
    }
}

test "type alias: Tuple( in type position is an unresolved name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\use_it :: (t: Tuple(i64, bool)) -> i64 { return 0; }
        \\main :: () {}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.main_file = "test.sx";
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);

    try std.testing.expect(diagnostics.hasErrors());
}

test "type alias: array element referencing a LATER-declared alias resolves via the deferred fixpoint" {
    // `A :: [2]B; B :: i64;` — aliases never adopt stubs, so the deferred
    // composite-alias fixpoint registers A only after B is known and the
    // element binds i64, not a size-0 layout.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\A :: [2]B;
        \\B :: i64;
        \\main :: () {}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.main_file = "test.sx";
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const a = lowering.program_index.lookup(.type_alias, "A").?;
    const a_info = module.types.get(a);
    try std.testing.expect(a_info == .array);
    try std.testing.expectEqual(@as(u32, 2), a_info.array.length);
    try std.testing.expectEqual(TypeId.i64, a_info.array.element); // NOT a stub
}

test "type alias: forward composite elements across all shapes adopt the real element type" {
    // The deferred composite-alias fixpoint, generalized to every kind. Each
    // alias' element is declared LATER, and the fixpoint adopts the real i64
    // element/pointee/param in all shapes — array / slice / optional / pointer
    // / function.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\ArrL :: [2]B;
        \\SliceL :: []B;
        \\OptL :: ?B;
        \\PtrL :: *B;
        \\FnL  :: (B) -> B;
        \\B :: i64;
        \\main :: () {}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.main_file = "test.sx";
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const arr = module.types.get(lowering.program_index.lookup(.type_alias, "ArrL").?);
    try std.testing.expect(arr == .array);
    try std.testing.expectEqual(TypeId.i64, arr.array.element); // NOT a stub

    const sl = module.types.get(lowering.program_index.lookup(.type_alias, "SliceL").?);
    try std.testing.expect(sl == .slice);
    try std.testing.expectEqual(TypeId.i64, sl.slice.element);

    const opt = module.types.get(lowering.program_index.lookup(.type_alias, "OptL").?);
    try std.testing.expect(opt == .optional);
    try std.testing.expectEqual(TypeId.i64, opt.optional.child);

    const ptr = module.types.get(lowering.program_index.lookup(.type_alias, "PtrL").?);
    try std.testing.expect(ptr == .pointer);
    try std.testing.expectEqual(TypeId.i64, ptr.pointer.pointee);

    const fnl = module.types.get(lowering.program_index.lookup(.type_alias, "FnL").?);
    try std.testing.expect(fnl == .function);
    try std.testing.expectEqual(TypeId.i64, fnl.function.params[0]);
    try std.testing.expectEqual(TypeId.i64, fnl.function.ret);
}

test "type alias: generic-instantiation element in a composite RHS instantiates for real" {
    // `AL :: [2]Box(i64);` must instantiate the generic element for real — a
    // non-empty struct with a real size — NOT an empty size-0 nominal with a
    // lying @sizeOf.
    // Uses a locally-declared generic so the bare-lower harness needs no std.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\Box :: struct($T: Type) { value: T; }
        \\AL :: [2]Box(i64);
        \\main :: () {}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.main_file = "test.sx";
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const al = lowering.program_index.lookup(.type_alias, "AL").?;
    const al_info = module.types.get(al);
    try std.testing.expect(al_info == .array);
    try std.testing.expectEqual(@as(u32, 2), al_info.array.length);
    // The element is a real, non-empty instantiated struct (Box(i64) holds an
    // i64), not a size-0 stub.
    const elem_size = module.types.sizeOf(al_info.array.element);
    try std.testing.expect(elem_size >= 8);
}

test "type alias: function-alias with a pointer to a LATER-declared nominal resolves" {
    // `H :: (rc: *Ctx) -> void; Ctx :: struct {...}` — a pointer to a forward
    // nominal is a well-formed pointer regardless of pointee completeness, so
    // the function alias must resolve to a real function type (the stdlib http
    // `RouteHandler :: (rc: *RouteCtx) -> void` forward-field pattern), not a
    // deferred-then-stubbed value.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\H :: (rc: *Ctx) -> void;
        \\Ctx :: struct { x: i64; }
        \\main :: () {}
        \\
    ;
    const source = try alloc.dupeZ(u8, src);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.main_file = "test.sx";
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());

    const h = lowering.program_index.lookup(.type_alias, "H").?;
    const h_info = module.types.get(h);
    try std.testing.expect(h_info == .function);
    try std.testing.expectEqual(@as(usize, 1), h_info.function.params.len);
    // The single param is a pointer (to the eventually-registered Ctx).
    const p0 = module.types.get(h_info.function.params[0]);
    try std.testing.expect(p0 == .pointer);
}

test "lower: assignment to a by-value loop capture is diagnosed as immutable, a real local is not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: () {
    //     for x in 0..3 { x += 100; }   // by-value capture → immutable, diagnosed
    //     y := 0;                       // real alloca local
    //     y += 100;                     // legal — NOT diagnosed
    // }
    // The capture `x` is a non-alloca scope binding with no store path
    // (a per-iteration read-only alias), so the compound store emits an
    // "immutable capture" error rather than falling through to a silent no-op
    // that reaches neither a container nor the capture's own copy.
    // The mutation of the ordinary `y` local stays clean.
    var zero = Node{ .span = span, .data = .{ .int_literal = .{ .value = 0 } } };
    var three = Node{ .span = span, .data = .{ .int_literal = .{ .value = 3 } } };
    const iterables = [_]ast.ForIterable{
        .{ .expr = &zero, .range_end = &three, .is_range = true },
    };
    const captures = [_]ast.ForCapture{
        .{ .name = "x", .span = span, .by_ref = false },
    };
    // body: { x += 100; }
    var x_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "x" } } };
    var hundred = Node{ .span = span, .data = .{ .int_literal = .{ .value = 100 } } };
    var x_bump = Node{ .span = span, .data = .{ .assignment = .{ .target = &x_ident, .op = .add_assign, .value = &hundred } } };
    const body_stmts = [_]*Node{&x_bump};
    var for_body = Node{ .span = span, .data = .{ .block = .{ .stmts = &body_stmts } } };
    var for_expr = Node{ .span = span, .data = .{ .for_expr = .{ .iterables = @constCast(&iterables), .captures = @constCast(&captures), .body = &for_body } } };

    // y := 0; y += 100;  (control: a real local mutates freely)
    var zero2 = Node{ .span = span, .data = .{ .int_literal = .{ .value = 0 } } };
    var y_decl = Node{ .span = span, .data = .{ .var_decl = .{ .name = "y", .name_span = span, .type_annotation = null, .value = &zero2 } } };
    var y_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "y" } } };
    var hundred2 = Node{ .span = span, .data = .{ .int_literal = .{ .value = 100 } } };
    var y_bump = Node{ .span = span, .data = .{ .assignment = .{ .target = &y_ident, .op = .add_assign, .value = &hundred2 } } };

    const stmts = [_]*Node{ &for_expr, &y_decl, &y_bump };
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const fd = ast.FnDecl{ .name = "main", .params = &.{}, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.lowerFunction(&fd, "main", false);

    var found_immutable = false;
    for (diags.items.items) |d| {
        if (d.level != .err) continue;
        if (std.mem.indexOf(u8, d.message, "cannot assign to immutable capture 'x'") != null) found_immutable = true;
        // The ordinary `y` local must NEVER be flagged — it is a real slot.
        try std.testing.expect(std.mem.indexOf(u8, d.message, "capture 'y'") == null);
    }
    try std.testing.expect(found_immutable);
}

test "lower: assignment to a function-local '::' const gets the constant message, not the capture one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diags = errors.DiagnosticList.init(alloc, "", "test.sx");
    defer diags.deinit();

    const span = ast.Span{ .start = 0, .end = 0 };

    // main :: () { c :: 5; c = 10; }
    // A function-local `::` const binds non-alloca (lowerConstDecl), so the
    // assignment lands in the same nonstore_binding arm as captures. It must
    // get the CONSTANT-family message — the capture wording ("capture by
    // reference with '*c'") is nonsense for a const. Undiagnosed, the store
    // is silently dropped, same as the capture shapes.
    var five = Node{ .span = span, .data = .{ .int_literal = .{ .value = 5 } } };
    var c_decl = Node{ .span = span, .data = .{ .const_decl = .{ .name = "c", .name_span = span, .type_annotation = null, .value = &five, .is_raw = false } } };
    var c_ident = Node{ .span = span, .data = .{ .identifier = .{ .name = "c" } } };
    var ten = Node{ .span = span, .data = .{ .int_literal = .{ .value = 10 } } };
    var c_assign = Node{ .span = span, .data = .{ .assignment = .{ .target = &c_ident, .op = .assign, .value = &ten } } };

    const stmts = [_]*Node{ &c_decl, &c_assign };
    var body = Node{ .span = span, .data = .{ .block = .{ .stmts = &stmts } } };
    const fd = ast.FnDecl{ .name = "main", .params = &.{}, .return_type = null, .body = &body };

    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diags;
    lowering.lowerFunction(&fd, "main", false);

    var found_const = false;
    for (diags.items.items) |d| {
        if (d.level != .err) continue;
        if (std.mem.indexOf(u8, d.message, "cannot assign to constant 'c'") != null) found_const = true;
        // The capture wording must NOT appear for a const.
        try std.testing.expect(std.mem.indexOf(u8, d.message, "immutable capture") == null);
    }
    try std.testing.expect(found_const);
}

// ── Inlined-body exit matrix ────────────────────────────────────────────

/// Where the inlined callee's completed exits land, read off its declared
/// return type. `unit` and `poison` reach a join carrying nothing; `diverges`
/// has no continuation at all.
const InlineDest = enum { value, unit, poison, diverges };

const InlineExitCell = struct {
    name: []const u8,
    dest: InlineDest,
    /// The callee has a path that leaves control where it stands.
    divergent_path: bool,
    /// The callee's declared return type never resolved, so the cell keeps its
    /// originating diagnostic.
    unresolved_ret: bool = false,
    body: []const u8,
    call: []const u8,
};

/// One `-> i32` caller per cell, so every law below is read against a function
/// whose ONLY real return is the one its own source wrote.
fn inlineExitSource(alloc: std.mem.Allocator, cell: InlineExitCell) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(alloc,
        \\spin :: () -> noreturn {{ spin(); }}
        \\Bad :: error {{ Nope }}
        \\{s}
        \\main :: () -> i32 {{ {s} }}
        \\
    , .{ cell.body, cell.call }, 0);
}

/// The exit protocol, read off the lowered IR of one cell. Every law holds for
/// every cell; which destination the callee classified to decides only WHICH
/// shape the join has.
fn checkInlineExitCell(cell: InlineExitCell) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const source = try inlineExitSource(alloc, cell);
    var p = try parser.Parser.init(alloc, source);
    const root = p.parse() catch return error.ParseFailed;

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, source, "test.sx");
    var lowering = Lowering.init(&module);
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);

    if (cell.unresolved_ret) {
        try std.testing.expect(diagnostics.hasErrors());
    } else {
        if (diagnostics.hasErrors()) {
            for (diagnostics.items.items) |d| std.debug.print("{s}: {s}\n", .{ cell.name, d.message });
            return error.UnexpectedDiagnostic;
        }
    }

    // The block invariants hold for the WHOLE module: a body that emitted into an already
    // closed block, or branched to a block of another function, is malformed
    // wherever it landed.
    for (module.functions.items) |func| {
        for (func.blocks.items) |blk| {
            for (blk.insts.items, 0..) |inst, i| {
                const terminates = switch (inst.op) {
                    .ret, .ret_void, .br, .cond_br, .switch_br, .@"unreachable" => true,
                    else => false,
                };
                if (terminates) try std.testing.expectEqual(blk.insts.items.len - 1, i);
                switch (inst.op) {
                    .br => |b| try std.testing.expect(b.target.index() < func.blocks.items.len),
                    .cond_br => |b| {
                        try std.testing.expect(b.then_target.index() < func.blocks.items.len);
                        try std.testing.expect(b.else_target.index() < func.blocks.items.len);
                    },
                    .switch_br => |b| {
                        try std.testing.expect(b.default.index() < func.blocks.items.len);
                        for (b.cases) |case| try std.testing.expect(case.target.index() < func.blocks.items.len);
                        for (b.category_cases) |case| {
                            try std.testing.expect(case.target.index() < func.blocks.items.len);
                            try std.testing.expectEqual(@as(usize, 0), func.blocks.items[case.target.index()].params.len);
                        }
                    },
                    else => {},
                }
            }
        }
    }

    const main_fid = lowering.resolveFuncByName("main") orelse return error.NoMain;
    const main_fn = &module.functions.items[@intFromEnum(main_fid)];

    // The caller's ONLY real return is the one its own source wrote. An
    // inlined body that emitted the caller's `ret` shows up here as a second.
    var real_rets: usize = 0;
    var diverged_blocks: usize = 0;
    for (main_fn.blocks.items) |blk| {
        for (blk.insts.items) |inst| switch (inst.op) {
            .ret, .ret_void => real_rets += 1,
            .@"unreachable" => diverged_blocks += 1,
            else => {},
        };
    }
    try std.testing.expectEqual(@as(usize, 1), real_rets);

    // The join exists exactly when the destination has a continuation.
    var joins = std.ArrayList(u32).empty;
    for (main_fn.blocks.items, 0..) |blk, i| {
        if (std.mem.startsWith(u8, module.types.getString(blk.name), "ct.ret_done")) try joins.append(alloc, @intCast(i));
    }
    if (cell.dest == .diverges) {
        try std.testing.expectEqual(@as(usize, 0), joins.items.len);
        try std.testing.expect(diverged_blocks > 0);
        return;
    }
    try std.testing.expectEqual(@as(usize, 1), joins.items.len);

    // The join's predecessors. A `value` destination loads its slot there
    // and every predecessor filled it exactly once; `unit` and `poison` reach
    // the same join carrying nothing, so neither loads nor stores.
    const join_idx = joins.items[0];
    const join = &main_fn.blocks.items[join_idx];
    var preds: usize = 0;
    for (main_fn.blocks.items) |blk| {
        if (blk.insts.items.len == 0) continue;
        const reaches = switch (blk.insts.items[blk.insts.items.len - 1].op) {
            .br => |b| b.target.index() == join_idx,
            .cond_br => |b| b.then_target.index() == join_idx or b.else_target.index() == join_idx,
            .switch_br => |b| blk: {
                if (b.default.index() == join_idx) break :blk true;
                for (b.cases) |case| if (case.target.index() == join_idx) break :blk true;
                for (b.category_cases) |case| if (case.target.index() == join_idx) break :blk true;
                break :blk false;
            },
            else => false,
        };
        if (reaches) preds += 1;
    }
    try std.testing.expect(preds > 0);

    if (cell.dest != .value) {
        // No slot exists, so the join has nothing to load and no exit filled
        // one. A poison destination additionally never allocates the type it
        // could not resolve — it hands back an undef of it.
        try std.testing.expect(join.insts.items.len > 0);
        try std.testing.expect(join.insts.items[0].op != .load);
        if (cell.dest == .poison) {
            try std.testing.expect(join.insts.items[0].op == .const_undef);
            try std.testing.expectEqual(TypeId.unresolved, join.insts.items[0].ty);
        }
        for (main_fn.blocks.items) |blk| {
            for (blk.insts.items) |inst| try std.testing.expect(inst.op != .alloca or inst.ty != .unresolved);
        }
        if (cell.divergent_path) try std.testing.expect(diverged_blocks > 0);
        return;
    }

    try std.testing.expect(join.insts.items.len > 0);
    const slot = switch (join.insts.items[0].op) {
        .load => |l| l.operand,
        else => return error.JoinDoesNotLoadItsSlot,
    };
    var storing_blocks: usize = 0;
    for (main_fn.blocks.items) |blk| {
        var stores: usize = 0;
        for (blk.insts.items) |inst| switch (inst.op) {
            .store => |s| if (s.ptr == slot) {
                stores += 1;
            },
            else => {},
        };
        if (stores == 0) continue;
        storing_blocks += 1;
        // Exactly one complete value, and it goes straight to the join.
        try std.testing.expectEqual(@as(usize, 1), stores);
        const term = blk.insts.items[blk.insts.items.len - 1].op;
        try std.testing.expect(term == .br and term.br.target.index() == join_idx);
    }
    // Every predecessor filled the slot, and nothing else did.
    try std.testing.expectEqual(preds, storing_blocks);

    if (cell.divergent_path) try std.testing.expect(diverged_blocks > 0);
}

test "inline exit: every inlined body form exits to its own destination, never the caller's `ret` (matrix)" {
    // The matrix is (declared return family) × (a completed explicit return) ×
    // (a path that diverges), plus the subentries whose written return operand
    // is ITSELF divergent. The callee takes a comptime `$t` so every cell is
    // inlined into `main`'s instruction stream, which is where the exit had to
    // stop being the caller's.
    const cells = [_]InlineExitCell{
        // `void` — a join with nothing to carry.
        .{ .name = "V00", .dest = .unit, .divergent_path = false, .call = "c(\"v\", 1); 11", .body = "c :: ($t: string, n: i64) -> void { }" },
        .{ .name = "V10", .dest = .unit, .divergent_path = false, .call = "c(\"v\", 1); 11", .body = "c :: ($t: string, n: i64) -> void { if n > 0 { return; } }" },
        .{ .name = "V01", .dest = .unit, .divergent_path = true, .call = "c(\"v\", 1); 11", .body = "c :: ($t: string, n: i64) -> void { if n > 5 { spin(); } }" },
        .{ .name = "V11", .dest = .unit, .divergent_path = true, .call = "c(\"v\", 1); 11", .body = "c :: ($t: string, n: i64) -> void { if n > 5 { spin(); } if n > 0 { return; } }" },
        .{ .name = "V11n", .dest = .unit, .divergent_path = true, .call = "c(\"v\", 1); 11", .body = "c :: ($t: string, n: i64) -> void { if n > 5 { return spin(); } if n > 0 { return; } }" },
        // A `return <value>;` in a `-> void` body is accepted: evaluated for its
        // effects, and stored nowhere.
        .{ .name = "Vdisc", .dest = .unit, .divergent_path = false, .call = "c(\"v\", 1); 11", .body = "c :: ($t: string, n: i64) -> void { if n > 0 { return n + 1; } }" },

        // Ordinary value — a slot and a join.
        .{ .name = "O00", .dest = .value, .divergent_path = false, .call = "xx c(\"o\", 1)", .body = "c :: ($t: string, n: i64) -> i64 { n + 1 }" },
        .{ .name = "O10", .dest = .value, .divergent_path = false, .call = "xx c(\"o\", 1)", .body = "c :: ($t: string, n: i64) -> i64 { if n > 0 { return n + 1; } 0 }" },
        .{ .name = "O01", .dest = .value, .divergent_path = true, .call = "xx c(\"o\", 1)", .body = "c :: ($t: string, n: i64) -> i64 { if n > 5 { spin(); } n + 1 }" },
        .{ .name = "O11", .dest = .value, .divergent_path = true, .call = "xx c(\"o\", 1)", .body = "c :: ($t: string, n: i64) -> i64 { if n > 5 { spin(); } if n > 0 { return n + 1; } 0 }" },
        .{ .name = "O11n", .dest = .value, .divergent_path = true, .call = "xx c(\"o\", 1)", .body = "c :: ($t: string, n: i64) -> i64 { if n > 5 { return spin(); } if n > 0 { return n + 1; } 0 }" },

        // Value-carrying failable — the success tag is appended before the
        // destination sees the value, by the trailing-value path and the
        // explicit-return path alike.
        .{ .name = "F00", .dest = .value, .divergent_path = false, .call = "xx (c(\"f\", 1) catch { 0 })", .body = "c :: ($t: string, n: i64) -> (i64, !Bad) { n + 1 }" },
        .{ .name = "F10", .dest = .value, .divergent_path = false, .call = "xx (c(\"f\", 1) catch { 0 })", .body = "c :: ($t: string, n: i64) -> (i64, !Bad) { if n > 0 { return n + 1; } 0 }" },
        .{ .name = "F01", .dest = .value, .divergent_path = true, .call = "xx (c(\"f\", 1) catch { 0 })", .body = "c :: ($t: string, n: i64) -> (i64, !Bad) { if n > 5 { spin(); } n + 1 }" },
        .{ .name = "F11", .dest = .value, .divergent_path = true, .call = "xx (c(\"f\", 1) catch { 0 })", .body = "c :: ($t: string, n: i64) -> (i64, !Bad) { if n > 5 { spin(); } if n > 0 { return n + 1; } 0 }" },
        .{ .name = "F11n", .dest = .value, .divergent_path = true, .call = "xx (c(\"f\", 1) catch { 0 })", .body = "c :: ($t: string, n: i64) -> (i64, !Bad) { if n > 5 { return spin(); } if n > 0 { return n + 1; } 0 }" },
        .{ .name = "Ferr", .dest = .value, .divergent_path = false, .call = "xx (c(\"f\", 1) catch { 0 })", .body = "c :: ($t: string, n: i64) -> (i64, !Bad) { if n < 0 { raise .Nope; } n + 1 }" },

        // Pure failable — the exit IS the error set, and a success exit carries
        // tag 0 whether the body fell off the end or wrote `return;`.
        .{ .name = "P00", .dest = .value, .divergent_path = false, .call = "c(\"p\", 1) catch { }; 11", .body = "c :: ($t: string, n: i64) -> !Bad { }" },
        .{ .name = "P10", .dest = .value, .divergent_path = false, .call = "c(\"p\", 1) catch { }; 11", .body = "c :: ($t: string, n: i64) -> !Bad { if n > 0 { return; } }" },
        .{ .name = "P01", .dest = .value, .divergent_path = true, .call = "c(\"p\", 1) catch { }; 11", .body = "c :: ($t: string, n: i64) -> !Bad { if n > 5 { spin(); } }" },
        .{ .name = "P11", .dest = .value, .divergent_path = true, .call = "c(\"p\", 1) catch { }; 11", .body = "c :: ($t: string, n: i64) -> !Bad { if n > 5 { spin(); } if n > 0 { return; } }" },
        .{ .name = "P11n", .dest = .value, .divergent_path = true, .call = "c(\"p\", 1) catch { }; 11", .body = "c :: ($t: string, n: i64) -> !Bad { if n > 5 { return spin(); } if n > 0 { return; } }" },
        .{ .name = "Perr", .dest = .value, .divergent_path = false, .call = "c(\"p\", 1) catch { }; 11", .body = "c :: ($t: string, n: i64) -> !Bad { if n < 0 { raise .Nope; } }" },

        // `noreturn` — no slot, no join, and no placeholder to hold a result.
        .{ .name = "N00", .dest = .diverges, .divergent_path = true, .call = "if 1 > 2 { c(\"n\"); } 11", .body = "c :: ($t: string) -> noreturn { }" },
        .{ .name = "Nfall", .dest = .diverges, .divergent_path = true, .call = "if 1 > 2 { c(\"n\"); } 11", .body = "c :: ($t: string) -> noreturn { spin(); }" },
        .{ .name = "Nret", .dest = .diverges, .divergent_path = true, .call = "if 1 > 2 { c(\"n\", 1); } 11", .body = "c :: ($t: string, n: i64) -> noreturn { if n > 0 { return; } spin(); }" },
        .{ .name = "NretD", .dest = .diverges, .divergent_path = true, .call = "if 1 > 2 { c(\"n\", 1); } 11", .body = "c :: ($t: string, n: i64) -> noreturn { if n > 0 { return spin(); } spin(); }" },
    };

    for (cells) |cell| {
        checkInlineExitCell(cell) catch |err| {
            std.debug.print("inline exit cell '{s}' failed: {s}\n", .{ cell.name, @errorName(err) });
            return err;
        };
    }
}

test "function bodies and signatures retain distinct environments in one file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var first_parser = try parser.Parser.init(alloc, "T :: U; U :: i64; K :: V; V :: 11; answer :: () -> T { K }");
    var second_parser = try parser.Parser.init(alloc, "T :: U; U :: i32; K :: V; V :: 22; answer :: () -> T { K }");
    const first = try first_parser.parse();
    const second = try second_parser.parse();
    var table = imports.DeclTable.init(alloc);
    const first_env = try table.internEnvironment("same.sx", &.{"first"});
    const second_env = try table.internEnvironment("same.sx", &.{"second"});
    for (first.data.root.decls) |node| try std.testing.expect(try table.claim(first_env, node));
    for (second.data.root.decls) |node| try std.testing.expect(try table.claim(second_env, node));
    const root_env = try table.internEnvironment("same.sx", &.{});
    var namespace = Node{ .span = first.span, .data = .{ .namespace_decl = .{
        .name = "first",
        .target_module_path = "same.sx",
        .decls = first.data.root.decls,
        .own_decls = first.data.root.decls,
    } } };
    try std.testing.expect(try table.claim(root_env, &namespace));

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);
    lowering.program_index.decl_table = &table;
    lowering.main_file = "same.sx";
    const declarations = try std.mem.concat(alloc, *Node, &.{ first.data.root.decls, second.data.root.decls });
    lowering.scanDecls(declarations);
    lowering.setCurrentEnvironment(second_env);
    const first_fn = &first.data.root.decls[4].data.fn_decl;
    const second_fn = &second.data.root.decls[4].data.fn_decl;
    const first_id = lowering.bareAuthorFuncId(first_fn, "answer", "same.sx");
    const second_id = lowering.bareAuthorFuncId(second_fn, "answer", "same.sx");
    try std.testing.expect(first_id != second_id);
    try std.testing.expectEqual(first_env, lowering.functionEnvironment(first_fn).?);
    try std.testing.expectEqual(second_env, lowering.current_environment.?);
    try std.testing.expectEqual(TypeId.i64, module.getFunction(first_id).ret);
    try std.testing.expectEqual(TypeId.i32, module.getFunction(second_id).ret);
    var values: [2]?i64 = .{ null, null };
    for ([_]FuncId{ first_id, second_id }, &values) |id, *value| {
        for (module.getFunction(id).blocks.items) |block| {
            for (block.insts.items) |instruction| {
                if (instruction.op == .const_int) value.* = instruction.op.const_int;
            }
        }
    }
    try std.testing.expectEqual(@as(?i64, 11), values[0]);
    try std.testing.expectEqual(@as(?i64, 22), values[1]);
    lowering.setCurrentEnvironment(root_env);
    try std.testing.expectEqual(first_fn, lowering.qualifiedFnMember("first.answer").?);
    try std.testing.expect(!lowering.program_index.contains(.function, "first.answer"));
}

test "expansion finality separates environments, names and retiring contributions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p = try parser.Parser.init(alloc,
        \\inline if true { x :: 1; y :: 2; }
        \\inline if true { x :: 3; }
        \\inline if true { x :: 4; }
    );
    const root = try p.parse();
    const drivers = root.data.root.decls;
    for (drivers) |driver| driver.source_file = "same.sx";
    var table = imports.DeclTable.init(alloc);
    const first = try table.internEnvironment("same.sx", &.{"first"});
    const second = try table.internEnvironment("same.sx", &.{"second"});
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);
    lowering.program_index.decl_table = &table;
    const work = &lowering.expansion;
    work.registerDriver(drivers[0], first, &table, null);
    work.registerDriver(drivers[0], first, &table, null);
    work.registerDriver(drivers[1], first, &table, null);
    work.registerDriver(drivers[2], second, &table, null);

    try std.testing.expect(!work.environmentFinal(first));
    try std.testing.expect(!work.environmentFinal(second));
    const x = try alloc.dupe(u8, "x");
    try std.testing.expect(work.mayDeclare(first, x));
    try std.testing.expect(work.mayDeclare(first, "y"));
    try std.testing.expect(!work.mayDeclare(second, "y"));
    work.folding = true;
    try std.testing.expect(!lowering.namespaceMissWaits(.{ .namespace = "ns", .environment = second, .member = "y" }));
    try std.testing.expect(work.awaited == null);
    try std.testing.expect(lowering.namespaceMissWaits(.{ .namespace = "ns", .environment = first, .member = "y" }));

    work.retire(drivers[0]);
    work.retire(drivers[0]);
    work.awaited = null;
    try std.testing.expect(!lowering.namespaceMissWaits(.{ .namespace = "ns", .environment = first, .member = "y" }));
    try std.testing.expect(!work.environmentFinal(first));
    try std.testing.expect(work.mayDeclare(first, x));
    work.retire(drivers[1]);
    try std.testing.expect(work.environmentFinal(first));
    try std.testing.expect(!work.mayDeclare(first, x));
    try std.testing.expect(!work.environmentFinal(second));
    try std.testing.expect(work.mayDeclare(second, x));
    work.retire(drivers[2]);
    try std.testing.expect(work.environmentFinal(second));
    try std.testing.expect(!work.mayDeclare(second, x));
}

test "namespace expansion keeps parked and published names in its environment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p = try parser.Parser.init(alloc,
        \\OperatingSystem :: enum { linux }
        \\inline if pending { pending :: true; }
        \\inline if true { ready :: 1; }
    );
    const root = try p.parse();
    for (root.data.root.decls) |driver| driver.source_file = "same.sx";
    var file_parser = try parser.Parser.init(alloc, "inline if top_pending { top_pending :: true; }");
    const file_root = try file_parser.parse();
    const file_driver = file_root.data.root.decls[0];
    file_driver.source_file = "same.sx";
    var namespace = Node{ .span = root.span, .source_file = "same.sx", .data = .{ .namespace_decl = .{
        .name = "nested",
        .target_module_path = "same.sx",
        .decls = root.data.root.decls,
        .own_decls = root.data.root.decls,
    } } };
    var table = imports.DeclTable.init(alloc);
    const file = try table.internEnvironment("same.sx", &.{});
    try std.testing.expect(try table.claim(file, &namespace));
    const nested = table.environment(file).namespaces.get("nested").?.environment;
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);
    lowering.program_index.decl_table = &table;
    lowering.main_file = "same.sx";
    lowering.setCurrentEnvironment(file);
    _ = @import("lower/expand.zig").expandModuleDrivers(&lowering, &.{ file_driver, &namespace });

    try std.testing.expect(lowering.expansion.mayDeclare(file, "top_pending"));
    try std.testing.expect(!lowering.expansion.mayDeclare(nested, "top_pending"));
    try std.testing.expect(!lowering.expansion.mayDeclare(file, "pending"));
    try std.testing.expect(!lowering.expansion.environmentFinal(nested));
    try std.testing.expect(lowering.expansion.mayDeclare(nested, "pending"));
    try std.testing.expect(!lowering.expansion.mayDeclare(nested, "ready"));
    try std.testing.expect(table.rawAuthor(file, "ready") == null);
    const ready = table.rawAuthor(nested, "ready").?;
    try std.testing.expectEqual(nested, table.get(ready.id).environment.?);
    lowering.setCurrentEnvironment(file);
    const miss = lowering.qualifiedMemberVerdict("nested.pending").missing;
    try std.testing.expectEqual(nested, miss.environment);
}

test "pending scope members and block imports retire at their owners" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p = try parser.Parser.init(alloc,
        \\inline if choose {
        \\    outer :: scope {
        \\        own :: 1;
        \\        inner :: scope { leaf :: 2; }
        \\        @import "part.sx";
        \\    }
        \\}
        \\outer :: scope { other :: 3; }
    );
    const root = try p.parse();
    var cache = imports.ModuleCache.init(alloc, &.{});
    const table = &cache.declarations;
    const file = try table.internEnvironment("main.sx", &.{});
    const file_block = try table.addBlock(file, null, root);
    const driver = root.data.root.decls[0];
    try table.prepareExpansion(driver, file_block);
    const pending = driver.data.if_expr.then_branch.data.block.stmts[0];
    const pending_block = pending.data.scope_decl.body_block.?;
    const outer = table.block(pending_block).environment;
    const sibling = root.data.root.decls[1];
    try ast.stampLexicalBlock(sibling, file_block, &table.signature_writers);
    const sibling_block = try table.addScopeBlock(file_block, sibling);
    const inner = table.findEnvironment(file, &.{ "outer", "inner" }).?;
    var imported = try parser.Parser.init(alloc, "offered :: true;");
    const imported_root = try imported.parse();
    const part = try table.internEnvironment("part.sx", &.{});
    try cache.modules.put("part.sx", .{
        .path = "part.sx",
        .environment = part,
        .decls = imported_root.data.root.decls,
        .own_decls = imported_root.data.root.decls,
    });
    var work = @import("lower/worklist.zig").Worklist.init(alloc);
    work.registerDriver(driver, file, table, &cache);
    try std.testing.expect(work.mayDeclare(file, "outer"));
    try std.testing.expect(!work.mayDeclare(file, "own"));
    try std.testing.expect(work.mayDeclare(outer, "own"));
    try std.testing.expect(work.mayDeclare(inner, "leaf"));
    try std.testing.expect(!work.mayDeclare(outer, "leaf"));
    var targets: std.ArrayList(imports.EnvironmentId) = .empty;
    work.pendingImports(outer, pending_block, &targets);
    try std.testing.expectEqualSlices(imports.EnvironmentId, &.{part}, targets.items);
    targets.clearRetainingCapacity();
    work.pendingImports(outer, sibling_block, &targets);
    try std.testing.expectEqual(@as(usize, 0), targets.items.len);
    try std.testing.expect(!work.mayDeclare(outer, "offered"));
    try std.testing.expectEqual(@as(usize, 0), table.block(pending_block).imports.items.len);
    try std.testing.expect(table.environment(outer).names.get("own") == null);
    work.retire(driver);
    try std.testing.expect(work.environmentFinal(file));
    try std.testing.expect(work.environmentFinal(outer));
    try std.testing.expect(work.environmentFinal(inner));
    work.pendingImports(outer, pending_block, &targets);
    try std.testing.expectEqual(@as(usize, 0), targets.items.len);
}

test "pending spreads keep member finality separate from environment closure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p = try parser.Parser.init(alloc,
        \\pool :: scope { ready :: true; }
        \\api :: scope {
        \\    inline if choose { ..pool; }
        \\    inline if later { other :: 1; }
        \\}
        \\api :: scope {}
    );
    const root = try p.parse();
    var table = imports.DeclTable.init(alloc);
    const file = try table.internEnvironment("main.sx", &.{});
    const file_block = try table.addBlock(file, null, root);
    for (root.data.root.decls) |decl| {
        try table.prepareExpansion(decl, file_block);
        try std.testing.expect(try table.claim(file, decl));
    }
    const pool = root.data.root.decls[0];
    const pool_env = table.block(pool.data.scope_decl.body_block.?).environment;
    try std.testing.expect(try table.claim(pool_env, pool.data.scope_decl.decls[0]));
    const api = root.data.root.decls[1];
    const api_env = table.block(api.data.scope_decl.body_block.?).environment;
    const sibling_block = root.data.root.decls[2].data.scope_decl.body_block.?;
    const spread_driver = api.data.scope_decl.decls[0];
    const other_driver = api.data.scope_decl.decls[1];
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var lowering = Lowering.init(&module);
    lowering.program_index.decl_table = &table;
    lowering.setCurrentEnvironment(api_env);
    lowering.current_lexical_block = sibling_block;
    const work = &lowering.expansion;
    work.registerDriver(spread_driver, api_env, &table, null);
    work.registerDriver(other_driver, api_env, &table, null);
    work.folding = true;
    try std.testing.expect(!work.environmentFinal(api_env));
    try std.testing.expect(!work.mayDeclare(api_env, "ready"));
    try std.testing.expect(lowering.bareNamePending("ready"));
    try std.testing.expect(!lowering.bareNamePending("absent"));
    try std.testing.expect(!lowering.bareNamePending("pool"));
    try std.testing.expect(lowering.namespaceMissWaits(.{ .namespace = "api", .environment = api_env, .member = "ready" }));
    try std.testing.expectEqual(@as(usize, 0), table.environment(api_env).spreads.items.len);
    work.retire(spread_driver);
    try std.testing.expect(!work.environmentFinal(api_env));
    try std.testing.expect(!lowering.bareNamePending("ready"));
    try std.testing.expect(!lowering.namespaceMissWaits(.{ .namespace = "api", .environment = api_env, .member = "ready" }));
    try std.testing.expect(lowering.bareNamePending("other"));
    work.retire(other_driver);
    try std.testing.expect(work.environmentFinal(api_env));
}

test "deferred spread in untaken branch preserves declaration order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = lowerTestIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const main_src =
        \\M :: scope { secret :: 1; }
        \\bad :: secret;
        \\inline if false { ..M; }
        \\main :: () -> i64 { 0 }
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = main_src });

    const absdir = try tmp.dir.realPathFileAlloc(io, ".", alloc);

    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    try std.testing.expect(cache.declarations.environment(mod.environment).file_has_spreads);

    const resolved_root = try alloc.create(Node);
    resolved_root.* = .{ .span = root.span, .data = .{ .root = .{ .decls = mod.decls } } };

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, main_source, main_path);
    var lowering = Lowering.init(&module);
    lowering.main_file = main_path;
    lowering.resolved_root = resolved_root;
    lowering.diagnostics = &diagnostics;
    lowering.program_index.import_graph = &import_graph;
    lowering.program_index.flat_import_graph = &flat_import_graph;
    lowering.program_index.decl_table = &cache.declarations;
    lowering.program_index.module_cache = &cache;

    lowering.lowerRoot(resolved_root);
    const bad_decl = mod.decls[1];
    lowering.setDeclarationContext(bad_decl);
    try std.testing.expect(lowering.lookupContext(mod.environment).order != null);
    try std.testing.expect(lowering.untakenDeclaration("secret", .bare) == null);
    for (diagnostics.items.items) |diag| {
        try std.testing.expect(std.mem.indexOf(u8, diag.message, "declared only in a branch that is not taken") == null);
    }
}

test "scanDecls finishes declarations across namespaces after primary registration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = lowerTestIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "a.sx",
        .data =
        \\@import "main.sx";
        \\ITEM :: Box(i64){ v = 42 };
        \\impl Show for Target {
        \\    get :: (self: *Target) -> i64 { self.v }
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "b.sx",
        .data =
        \\@import "main.sx";
        \\B_ITEM :: Box(i64){ v = 42 };
        \\Pair :: [2]Color;
        \\IntBox :: Box(i64);
        \\N :: ARR.len;
        \\count :: () -> i64 {
        \\    p : Pair = .[Color.red, Color.green];
        \\    b := IntBox{ v = N + B_ITEM.v };
        \\    b.v + p.len
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.sx",
        .data =
        \\@import "a.sx";
        \\ARR :: .[10, 20, 30];
        \\ns :: @import "b.sx";
        \\Show :: constraint {
        \\    get :: (self: *Self) -> i64;
        \\}
        \\Target :: struct {
        \\    v: i64;
        \\}
        \\Color :: enum {
        \\    red;
        \\    green;
        \\}
        \\Box :: struct ($T: Type) {
        \\    v: T;
        \\}
        \\useShow :: (x: $T/Show) -> i64 { x.get() }
        \\main :: () -> i64 {
        \\    t := Target{ v = ITEM.v };
        \\    useShow(t) + ns.count()
        \\}
        \\
        ,
    });

    const absdir = try tmp.dir.realPathFileAlloc(io, ".", alloc);

    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    const resolved_root = try alloc.create(Node);
    resolved_root.* = .{ .span = root.span, .data = .{ .root = .{ .decls = mod.decls } } };

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, main_source, main_path);
    var lowering = Lowering.init(&module);
    lowering.main_file = main_path;
    lowering.resolved_root = resolved_root;
    lowering.diagnostics = &diagnostics;
    lowering.program_index.import_graph = &import_graph;
    lowering.program_index.flat_import_graph = &flat_import_graph;
    lowering.program_index.decl_table = &cache.declarations;
    lowering.program_index.module_cache = &cache;

    lowering.lowerRoot(resolved_root);
    try std.testing.expect(!diagnostics.hasErrors());

    const a_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/a.sx", .{absdir}));
    const b_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/b.sx", .{absdir}));
    const idx = &lowering.program_index;
    const b_env = idx.declarations().fileEnvironment(b_path);
    const item = idx.lookupInEnvironment(.module_const, idx.declarations().fileEnvironment(a_path), "ITEM").?;
    try std.testing.expect(item.value.data == .struct_literal);
    const b_item = idx.lookupInEnvironment(.module_const, b_env, "B_ITEM").?;
    try std.testing.expect(b_item.value.data == .struct_literal);
    const pair_ty = idx.lookupInEnvironment(.type_alias, b_env, "Pair").?;
    try std.testing.expect(pair_ty != .unresolved);
    const pair_info = module.types.get(pair_ty);
    try std.testing.expect(pair_info == .array);
    try std.testing.expectEqual(@as(u32, 2), pair_info.array.length);
    try std.testing.expect(module.types.get(pair_info.array.element) == .@"enum");
    const int_box_ty = idx.lookupInEnvironment(.type_alias, b_env, "IntBox").?;
    try std.testing.expect(int_box_ty != .unresolved);
    try std.testing.expect(module.types.get(int_box_ty) == .@"struct");
    const n_const = idx.lookupInEnvironment(.module_const, b_env, "N").?;
    try std.testing.expectEqual(TypeId.i64, n_const.ty);
    try std.testing.expectEqual(@as(u32, 1), lowering.registered_protocol_impls.count());
}

test "invalid const_decl in acyclic namespace is diagnosed once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = lowerTestIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "b.sx",
        .data =
        \\BAD : i32 : "oops";
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.sx",
        .data =
        \\ns :: @import "b.sx";
        \\main :: () -> i64 { 0 }
        \\
        ,
    });

    const absdir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    const resolved_root = try alloc.create(Node);
    resolved_root.* = .{ .span = root.span, .data = .{ .root = .{ .decls = mod.decls } } };

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, main_source, main_path);
    var lowering = Lowering.init(&module);
    lowering.main_file = main_path;
    lowering.resolved_root = resolved_root;
    lowering.diagnostics = &diagnostics;
    lowering.program_index.import_graph = &import_graph;
    lowering.program_index.flat_import_graph = &flat_import_graph;
    lowering.program_index.decl_table = &cache.declarations;
    lowering.program_index.module_cache = &cache;

    lowering.lowerRoot(resolved_root);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.items.len);
}

test "cyclic namespace binds ready builtin type constructor alias before fields and signatures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = lowerTestIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "b.sx",
        .data =
        \\@import "main.sx";
        \\Vec4 :: @Vector(4, f32);
        \\Holder :: struct {
        \\    v: Vec4;
        \\}
        \\head :: (v: Vec4) -> f32 { v[0] }
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.sx",
        .data =
        \\b :: @import "b.sx";
        \\MainHolder :: struct {
        \\    v: b.Vec4;
        \\}
        \\main :: () -> i64 {
        \\    v : b.Vec4 = .[1.0, 2.0, 3.0, 4.0];
        \\    h := b.Holder{ v = v };
        \\    mh := MainHolder{ v = h.v };
        \\    if b.head(mh.v) > 0.0 { return 1; }
        \\    0
        \\}
        \\
        ,
    });

    const absdir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    const resolved_root = try alloc.create(Node);
    resolved_root.* = .{ .span = root.span, .data = .{ .root = .{ .decls = mod.decls } } };

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, main_source, main_path);
    var lowering = Lowering.init(&module);
    lowering.main_file = main_path;
    lowering.resolved_root = resolved_root;
    lowering.diagnostics = &diagnostics;
    lowering.program_index.import_graph = &import_graph;
    lowering.program_index.flat_import_graph = &flat_import_graph;
    lowering.program_index.decl_table = &cache.declarations;
    lowering.program_index.module_cache = &cache;

    lowering.lowerRoot(resolved_root);
    try std.testing.expect(!diagnostics.hasErrors());

    const b_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/b.sx", .{absdir}));
    const idx = &lowering.program_index;
    const b_env = idx.declarations().fileEnvironment(b_path);
    const vec4_ty = idx.lookupInEnvironment(.type_alias, b_env, "Vec4").?;
    const vec4_info = module.types.get(vec4_ty);
    try std.testing.expect(vec4_info == .vector);
    try std.testing.expectEqual(@as(u32, 4), vec4_info.vector.length);
    try std.testing.expectEqual(TypeId.f32, vec4_info.vector.element);

    const holder_ty = module.types.findByName(module.types.internString("Holder")).?;
    const holder_info = module.types.get(holder_ty);
    try std.testing.expect(holder_info == .@"struct");
    try std.testing.expectEqual(@as(usize, 1), holder_info.@"struct".fields.len);
    try std.testing.expectEqual(vec4_ty, holder_info.@"struct".fields[0].ty);

    const main_holder_ty = module.types.findByName(module.types.internString("MainHolder")).?;
    const main_holder_info = module.types.get(main_holder_ty);
    try std.testing.expect(main_holder_info == .@"struct");
    try std.testing.expectEqual(@as(usize, 1), main_holder_info.@"struct".fields.len);
    try std.testing.expectEqual(vec4_ty, main_holder_info.@"struct".fields[0].ty);

    lowering.setCurrentEnvironment(mod.environment);
    const head_fd = lowering.qualifiedFnMember("b.head").?;
    const head_fid = lowering.declFuncId(head_fd).?;
    const head_fn = module.getFunction(head_fid);
    try std.testing.expectEqual(@as(usize, 1), head_fn.params.len);
    try std.testing.expectEqual(vec4_ty, head_fn.params[0].ty);
    try std.testing.expectEqual(TypeId.f32, head_fn.ret);
}

test "failing generic alias resolved on demand in cyclic namespace diagnoses once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = lowerTestIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "b.sx",
        .data =
        \\@import "main.sx";
        \\Holder :: struct {
        \\    bad: BadBox;
        \\}
        \\BadBox :: Box(-1);
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.sx",
        .data =
        \\b :: @import "b.sx";
        \\Box :: struct ($N: u32) {
        \\    x: i64;
        \\}
        \\main :: () -> i64 { 0 }
        \\
        ,
    });

    const absdir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    const resolved_root = try alloc.create(Node);
    resolved_root.* = .{ .span = root.span, .data = .{ .root = .{ .decls = mod.decls } } };

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, main_source, main_path);
    var lowering = Lowering.init(&module);
    lowering.main_file = main_path;
    lowering.resolved_root = resolved_root;
    lowering.diagnostics = &diagnostics;
    lowering.program_index.import_graph = &import_graph;
    lowering.program_index.flat_import_graph = &flat_import_graph;
    lowering.program_index.decl_table = &cache.declarations;
    lowering.program_index.module_cache = &cache;

    lowering.lowerRoot(resolved_root);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.items.len);
}

test "acyclic child namespace of cyclic module finishes before caller fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = lowerTestIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "x.sx",
        .data =
        \\X_ARR :: .[1, 2, 3];
        \\X_N :: X_ARR.len;
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "b.sx",
        .data =
        \\@import "main.sx";
        \\x :: @import "x.sx";
        \\Buf :: struct {
        \\    data: [x.X_N]u8;
        \\}
        \\len :: () -> i64 {
        \\    buf := Buf{ data = .[1, 2, 3] };
        \\    buf.data.len
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.sx",
        .data =
        \\b :: @import "b.sx";
        \\main :: () -> i64 { b.len() }
        \\
        ,
    });

    const absdir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    const resolved_root = try alloc.create(Node);
    resolved_root.* = .{ .span = root.span, .data = .{ .root = .{ .decls = mod.decls } } };

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, main_source, main_path);
    var lowering = Lowering.init(&module);
    lowering.main_file = main_path;
    lowering.resolved_root = resolved_root;
    lowering.diagnostics = &diagnostics;
    lowering.program_index.import_graph = &import_graph;
    lowering.program_index.flat_import_graph = &flat_import_graph;
    lowering.program_index.decl_table = &cache.declarations;
    lowering.program_index.module_cache = &cache;

    lowering.lowerRoot(resolved_root);
    try std.testing.expect(!diagnostics.hasErrors());

    const buf_ty = module.types.findByName(module.types.internString("Buf")).?;
    const buf_info = module.types.get(buf_ty);
    try std.testing.expect(buf_info == .@"struct");
    try std.testing.expectEqual(@as(usize, 1), buf_info.@"struct".fields.len);
    const data_info = module.types.get(buf_info.@"struct".fields[0].ty);
    try std.testing.expect(data_info == .array);
    try std.testing.expectEqual(@as(u32, 3), data_info.array.length);
    try std.testing.expectEqual(TypeId.u8, data_info.array.element);
}

test "namespace boundary defers dependency whose branch-expanded import is unclaimed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = lowerTestIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "d2.sx",
        .data =
        \\D2Alias :: i64;
        \\D2ARR :: .[10, 20, 30];
        \\D2Box :: struct ($T: Type) {
        \\    v: T;
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "d1.sx",
        .data =
        \\inline if true {
        \\    @import "d2.sx";
        \\}
        \\Pair :: [2]D2Alias;
        \\N :: D2ARR.len;
        \\ITEM :: D2Box(i64){ v = 42 };
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "b.sx",
        .data =
        \\@import "d1.sx";
        \\B_N :: N;
        \\useD1 :: () -> i64 {
        \\    p : Pair = .[1, 2];
        \\    ITEM.v + B_N + p.len
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.sx",
        .data =
        \\@import "d1.sx";
        \\ns :: @import "b.sx";
        \\check :: () -> bool { true }
        \\inline if @run check() {
        \\    OK :: 1;
        \\}
        \\main :: () -> i64 {
        \\    ns.useD1() + OK
        \\}
        \\
        ,
    });

    const absdir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    const resolved_root = try alloc.create(Node);
    resolved_root.* = .{ .span = root.span, .data = .{ .root = .{ .decls = mod.decls } } };

    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, main_source, main_path);
    var lowering = Lowering.init(&module);
    lowering.main_file = main_path;
    lowering.resolved_root = resolved_root;
    lowering.diagnostics = &diagnostics;
    lowering.program_index.import_graph = &import_graph;
    lowering.program_index.flat_import_graph = &flat_import_graph;
    lowering.program_index.decl_table = &cache.declarations;
    lowering.program_index.module_cache = &cache;

    lowering.lowerRoot(resolved_root);
    try std.testing.expect(!diagnostics.hasErrors());

    const d1_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/d1.sx", .{absdir}));
    const b_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/b.sx", .{absdir}));
    const idx = &lowering.program_index;
    const d1_env = idx.declarations().fileEnvironment(d1_path);
    const b_env = idx.declarations().fileEnvironment(b_path);
    const pair_ty = idx.lookupInEnvironment(.type_alias, d1_env, "Pair").?;
    const pair_info = module.types.get(pair_ty);
    try std.testing.expect(pair_info == .array);
    try std.testing.expectEqual(@as(u32, 2), pair_info.array.length);
    try std.testing.expectEqual(TypeId.i64, pair_info.array.element);
    const n_const = idx.lookupInEnvironment(.module_const, d1_env, "N").?;
    try std.testing.expectEqual(TypeId.i64, n_const.ty);
    const item = idx.lookupInEnvironment(.module_const, d1_env, "ITEM").?;
    try std.testing.expect(item.value.data == .struct_literal);
    try std.testing.expect(module.types.get(item.ty) == .@"struct");
    const b_n = idx.lookupInEnvironment(.module_const, b_env, "B_N").?;
    try std.testing.expectEqual(TypeId.i64, b_n.ty);
}

test "deferred site index materializes on prefixFor and count" {
    const source_site = @import("../source_site.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p = try parser.Parser.init(alloc, "emit :: () { send(); }");
    const root = try p.parse();

    var by_prefix = source_site.initDeferred(alloc, root.data.root.decls, .{ .main_file = "app/main.sx" });
    defer by_prefix.deinit();
    try std.testing.expect(by_prefix.prefixFor("app.main.emit") != null);

    var by_count = source_site.initDeferred(alloc, root.data.root.decls, .{ .main_file = "app/main.sx" });
    defer by_count.deinit();
    try std.testing.expect(by_count.count() > 0);
}

test "inferred array length lowers to concrete fixed arrays and rejects invalid positions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    {
        const src =
            \\BYTES : [_]u8 : "abc";
            \\ZBYTES : [_:0]u8 : "hi";
            \\BASE : [_]i32 : .[1, 2];
            \\EXT : [_]i32 : .[ ..BASE, 3, 4 ];
            \\BRACE_EXT :: [_]i32{ ..BASE, 5 };
            \\DOT_EXT : [_]i32 : .{ ..BASE, 6 };
            \\RUN_ELEM :: @run {
            \\    x : [_]u8 = .[1, 3];
            \\    x[1]
            \\};
            \\RUN_ARR :: @run {
            \\    s : [_]u8 = "ab";
            \\    s
            \\};
            \\pick :: () -> $R {
            \\    x : [_]u8 = .[4, 9];
            \\    return x[1];
            \\}
            \\main :: () -> i64 {
            \\    a := [_]u8.[1, 2, 3];
            \\    b : [_]u8 = a;
            \\    BYTES.len + ZBYTES.len + EXT.len + BRACE_EXT.len + DOT_EXT.len + b.len + (RUN_ELEM as i64) + RUN_ARR.len + (pick() as i64)
            \\}
        ;
        var p = try parser.Parser.init(alloc, src);
        const root = try p.parse();
        var module = ir_mod.Module.init(alloc);
        defer module.deinit();
        var diagnostics = errors.DiagnosticList.init(alloc, src, "test.sx");
        var lowering = Lowering.init(&module);
        lowering.diagnostics = &diagnostics;
        lowering.lowerRoot(root);
        try std.testing.expect(!diagnostics.hasErrors());

        const bytes_info = module.types.get(lowering.program_index.lookup(.module_const, "BYTES").?.ty);
        try std.testing.expect(bytes_info == .array);
        try std.testing.expectEqual(@as(u32, 3), bytes_info.array.length);
        try std.testing.expectEqual(TypeId.u8, bytes_info.array.element);
        try std.testing.expectEqual(@as(?i64, null), bytes_info.array.sentinel);

        const zbytes_info = module.types.get(lowering.program_index.lookup(.module_const, "ZBYTES").?.ty);
        try std.testing.expect(zbytes_info == .array);
        try std.testing.expectEqual(@as(u32, 2), zbytes_info.array.length);
        try std.testing.expectEqual(TypeId.u8, zbytes_info.array.element);
        try std.testing.expectEqual(@as(?i64, 0), zbytes_info.array.sentinel);

        const ext_info = module.types.get(lowering.program_index.lookup(.module_const, "EXT").?.ty);
        try std.testing.expect(ext_info == .array);
        try std.testing.expectEqual(@as(u32, 4), ext_info.array.length);
        try std.testing.expectEqual(TypeId.i32, ext_info.array.element);

        const brace_ext_info = module.types.get(lowering.program_index.lookup(.module_const, "BRACE_EXT").?.ty);
        try std.testing.expect(brace_ext_info == .array);
        try std.testing.expectEqual(@as(u32, 3), brace_ext_info.array.length);
        try std.testing.expectEqual(TypeId.i32, brace_ext_info.array.element);

        const dot_ext_info = module.types.get(lowering.program_index.lookup(.module_const, "DOT_EXT").?.ty);
        try std.testing.expect(dot_ext_info == .array);
        try std.testing.expectEqual(@as(u32, 3), dot_ext_info.array.length);
        try std.testing.expectEqual(TypeId.i32, dot_ext_info.array.element);

        try std.testing.expectEqual(TypeId.u8, lowering.program_index.lookup(.global, "RUN_ELEM").?.ty);
        const run_arr_info = module.types.get(lowering.program_index.lookup(.global, "RUN_ARR").?.ty);
        try std.testing.expect(run_arr_info == .array);
        try std.testing.expectEqual(@as(u32, 2), run_arr_info.array.length);
        try std.testing.expectEqual(TypeId.u8, run_arr_info.array.element);
    }

    const bad_sources = [_][:0]const u8{
        "Box :: struct ($T: Type) { a: [_]T; }\nmain :: () {}",
        "f :: (a: [_]$T) {}\nmain :: () {}",
        "A :: [_]i32;\nmain :: () {}",
        "main :: () { x : [_]i32; _ = x; }",
        "main :: () { x : [_][_]i32 = .[ .[1], .[2] ]; _ = x; }",
        "G :: [_]i32{ ..123, 3 };\nmain :: () {}",
        "G : [_]i32 : .{ ..123, 3 };\nmain :: () {}",
    };
    for (bad_sources) |src| {
        var p = try parser.Parser.init(alloc, src);
        const root = try p.parse();
        var module = ir_mod.Module.init(alloc);
        defer module.deinit();
        var diagnostics = errors.DiagnosticList.init(alloc, src, "bad.sx");
        var lowering = Lowering.init(&module);
        lowering.diagnostics = &diagnostics;
        lowering.lowerRoot(root);
        try std.testing.expect(diagnostics.hasErrors());
    }
}

test "inferred array length spread cycles report the cycle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cases = [_]struct {
        src: [:0]const u8,
        expected: []const u8,
        forbidden: []const u8,
    }{
        .{
            .src = "G :: [_]i32{ ..G, 3 };\nmain :: () -> i32 { G[0] }",
            .expected = "constant 'G' depends on itself",
            .forbidden = "literal spread requires",
        },
        .{
            .src = "G : [_]i32 : .{ ..H, 3 };\nH : [_]i32 : .{ ..G, 3 };\nmain :: () -> i32 { G[0] }",
            .expected = "constant 'G' depends on itself",
            .forbidden = "literal spread requires",
        },
        .{
            .src = "V : [_]i32 = .{ ..V, 1 };\nmain :: () -> i32 { V[0] }",
            .expected = "constant 'V' depends on itself",
            .forbidden = "must be initialized by a compile-time constant",
        },
        .{
            .src = "SL : []i32 = .[1, 2];\nG :: [_]i32{ ..H, 3 };\nH :: [_]i32{ ..SL };\nmain :: () -> i32 { G[0] }",
            .expected = "literal spread requires a pack, struct or fixed-length array value",
            .forbidden = "depends on itself",
        },
    };

    for (cases) |c| {
        var p = try parser.Parser.init(alloc, c.src);
        const root = try p.parse();
        var module = ir_mod.Module.init(alloc);
        defer module.deinit();
        var diagnostics = errors.DiagnosticList.init(alloc, c.src, "cycle.sx");
        var lowering = Lowering.init(&module);
        lowering.diagnostics = &diagnostics;
        lowering.lowerRoot(root);
        try std.testing.expectEqual(@as(usize, 1), diagnostics.errorCount());
        const msg = diagnostics.items.items[0].message;
        try std.testing.expect(std.mem.indexOf(u8, msg, c.expected) != null);
        try std.testing.expect(std.mem.indexOf(u8, msg, c.forbidden) == null);
    }
}

test "array brace module constants reading own length report a cycle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cycle_cases = [_]struct {
        src: [:0]const u8,
        expected: []const u8,
    }{
        .{
            .src = "G : [2]i32 : .{ 1, G.len as i32 };\nmain :: () -> i32 { G[1] }",
            .expected = "constant 'G' depends on itself",
        },
        .{
            .src = "G :: [_]i32{ 1, G.len as i32 };\nmain :: () -> i32 { G[1] }",
            .expected = "constant 'G' depends on itself",
        },
        .{
            .src = "A : [2]i32 : .{ 1, B.len as i32 };\nB : [2]i32 : .{ 1, A.len as i32 };\nmain :: () -> i32 { A[1] }",
            .expected = "constant 'A' depends on itself",
        },
        .{
            .src = "H :: G.len;\nG : [2]i32 : .{ 1, H as i32 };\nmain :: () -> i32 { G[1] }",
            .expected = "constant 'G' depends on itself",
        },
    };

    for (cycle_cases) |c| {
        var p = try parser.Parser.init(alloc, c.src);
        const root = try p.parse();
        var table = imports.DeclTable.init(alloc);
        const file = try table.internEnvironment("len_cycle.sx", &.{});
        for (root.data.root.decls) |decl| try std.testing.expect(try table.claim(file, decl));
        var module = ir_mod.Module.init(alloc);
        defer module.deinit();
        var diagnostics = errors.DiagnosticList.init(alloc, c.src, "len_cycle.sx");
        var lowering = Lowering.init(&module);
        lowering.main_file = "len_cycle.sx";
        lowering.program_index.decl_table = &table;
        lowering.diagnostics = &diagnostics;
        lowering.lowerRoot(root);
        try std.testing.expectEqual(@as(usize, 1), diagnostics.errorCount());
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.items.items[0].message, c.expected) != null);
    }

    const ok_src: [:0]const u8 =
        "A :: [_]i32{ 1, B.len as i32 };\n" ++
        "B :: [_]i32{ 1, 2 };\n" ++
        "main :: () -> i32 { A[1] }";
    var p = try parser.Parser.init(alloc, ok_src);
    const root = try p.parse();
    var table = imports.DeclTable.init(alloc);
    const file = try table.internEnvironment("len_ok.sx", &.{});
    for (root.data.root.decls) |decl| try std.testing.expect(try table.claim(file, decl));
    var module = ir_mod.Module.init(alloc);
    defer module.deinit();
    var diagnostics = errors.DiagnosticList.init(alloc, ok_src, "len_ok.sx");
    var lowering = Lowering.init(&module);
    lowering.main_file = "len_ok.sx";
    lowering.program_index.decl_table = &table;
    lowering.diagnostics = &diagnostics;
    lowering.lowerRoot(root);
    try std.testing.expect(!diagnostics.hasErrors());
}
