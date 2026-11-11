const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const imports = @import("imports.zig");
const lookup = @import("name_lookup.zig");

test "an environment's spreads are the published ones in block order, then the lookup's pending ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p = try parser.Parser.init(alloc,
        \\geo :: scope { ..first; ..undecided; }
        \\geo :: scope { ..second; }
        \\..elsewhere;
    );
    const root = try p.parse();
    var table = imports.DeclTable.init(std.testing.allocator);
    defer table.deinit();
    const file = try table.internEnvironment("main.sx", &.{});
    const file_block = try table.addBlock(file, null, root);
    const decls = root.data.root.decls;
    for (decls) |decl| try table.prepareExpansion(decl, file_block);
    const opened = decls[0].data.scope_decl;
    const reopened = decls[1].data.scope_decl;
    const first = opened.decls[0];
    const undecided = opened.decls[1];
    const second = reopened.decls[0];
    const elsewhere = decls[2];
    try table.recordSpread(reopened.body_block.?, second, .published);
    try table.recordSpread(opened.body_block.?, first, .published);

    const geo = lookup.Context{ .table = &table, .environment = table.block(opened.body_block.?).environment };
    var query = lookup.Query(void).init({}, alloc);
    defer query.deinit();
    try expectSpreads(&.{ first, second }, query.spreads(geo));
    query.contributions = .{ .declarations = &.{}, .spreads = &.{ elsewhere, undecided }, .imports = &.{} };
    try expectSpreads(&.{ first, second, undecided }, query.spreads(geo));
}

fn expectSpreads(expected: []const *const ast.Node, spreads: lookup.Spreads) !void {
    var actual = spreads;
    for (expected) |node| try std.testing.expectEqual(node, actual.next().?);
    try std.testing.expectEqual(null, actual.next());
}
