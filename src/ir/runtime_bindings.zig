//! The functions the compiler CALLS rather than implements. Each is an
//! ordinary declaration in its owner module, bound by that (module, scope,
//! name) identity and called by function id, so the name carries no
//! privilege, needs no import at the site, and is never spelled into
//! synthesized source. The `@` registry (`contracts.zig`) is the other class:
//! names the compiler implements or expands.

const std = @import("std");

pub const Binding = struct {
    /// The owner module, as an import path suffix.
    module: []const u8,
    /// The path of the scope in the owner module that declares it: empty for
    /// a declaration of the file itself.
    scope: []const []const u8 = &.{},
    /// The declaration's name in that scope.
    name: []const u8,
    /// The entry `main` calls it, with no argument, before its body. It makes
    /// a resource of the process that user code could take first.
    start: bool = false,
};

pub const entries = [_]Binding{
    .{ .module = "modules/std/core.sx", .name = "castPanic" },
    .{ .module = "modules/std/threaded.sx", .scope = &.{"threaded"}, .name = "makeThreadKey", .start = true },
    .{ .module = "modules/std/dispatch.sx", .scope = &.{"dispatch"}, .name = "makeFiberKey", .start = true },
};

pub fn find(name: []const u8) ?Binding {
    for (entries) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    return null;
}

test "every binding is found by its own name" {
    for (entries) |e| {
        const got = find(e.name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(e.module, got.module);
    }
    try std.testing.expect(find("write") == null);
}

test "sx-boot calls the start bindings of this table, in its order" {
    const corpus_paths = @import("corpus_paths");
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const path = try std.fs.path.join(a, &.{ corpus_paths.build_root, "compiler/sema/decl.sx" });
    const src = try std.Io.Dir.readFileAlloc(.cwd(), io, path, a, .limited(1 << 24));
    const call = "emitStartBinding(ctx, ";
    var got: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, code, call)) try got.append(a, code[call.len..]);
    }

    var want: std.ArrayList([]const u8) = .empty;
    for (entries) |e| {
        if (!e.start) continue;
        try std.testing.expectEqual(@as(usize, 1), e.scope.len);
        try want.append(a, try std.fmt.allocPrint(a, "\"{s}\", \"{s}\", \"{s}\");", .{ e.module, e.scope[0], e.name }));
    }
    try std.testing.expectEqual(want.items.len, got.items.len);
    for (want.items, got.items) |w, g| try std.testing.expectEqualStrings(w, g);
}
