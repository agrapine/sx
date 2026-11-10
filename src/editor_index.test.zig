const std = @import("std");
const imports = @import("imports.zig");
const editor_index = @import("editor_index.zig");

fn file(alloc: std.mem.Allocator, index: usize) !*editor_index.Selection {
    const table = try alloc.create(imports.DeclTable);
    table.* = imports.DeclTable.init(alloc);
    const selection = try alloc.create(editor_index.Selection);
    selection.* = editor_index.Selection.init(alloc);
    selection.context = .{ .table = table, .environment = try table.internEnvironment(try std.fmt.allocPrint(alloc, "ladder/{d}.sx", .{index}), &.{}) };
    return selection;
}

test "editor index: a file reached past imports shared along many paths is found by its table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Each rung imports the next two, so the last is reached along as many
    // paths as the 64th Fibonacci number. The root imports the ladder before
    // the file it then looks up.
    var rungs: [64]*editor_index.Selection = undefined;
    for (&rungs, 0..) |*rung, i| rung.* = try file(alloc, i);
    var i: usize = rungs.len;
    while (i > 0) {
        i -= 1;
        for (rungs[i + 1 .. @min(i + 3, rungs.len)]) |next| try rungs[i].addImport(null, next);
    }
    const target = try file(alloc, rungs.len);
    const imported = try file(alloc, rungs.len + 1);
    try target.addImport(null, imported);
    const root = try file(alloc, rungs.len + 2);
    try root.addImport(null, rungs[0]);
    try root.addImport(null, target);

    var found = std.ArrayList(editor_index.DeclarationContext).empty;
    try root.plainImports(target.context.?, &found);
    try std.testing.expectEqual(1, found.items.len);
    try std.testing.expectEqual(imported.context.?.table, found.items[0].table);
}
