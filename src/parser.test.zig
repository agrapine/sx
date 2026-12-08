// Parser tests — pin parse-level shapes the example corpus can't isolate
// (the corpus runs the full `sx run` pipeline, never the parser alone).

const std = @import("std");
const ast = @import("ast.zig");
const Node = ast.Node;
const Parser = @import("parser.zig").Parser;

test "parser rejects a decimal exponent that overflows f64" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "HUGE :: 1e309;");
    try std.testing.expectError(error.ParseError, parser.parse());
    try std.testing.expectEqualStrings("float literal overflow", parser.err_msg.?);
    try std.testing.expectEqual(@as(?u32, 8), parser.err_offset);
}

// The comptime type-metaprogramming surface must PARSE — the data types as
// struct/enum decls, and the bodyless `@` declarations.
test "parser: comptime type-metaprogramming surface parses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\VariantInfo :: struct {
        \\    name: string;
        \\    payload: Type;
        \\}
        \\EnumInfo :: struct {
        \\    name: string;
        \\    variants: []VariantInfo;
        \\}
        \\TypeInfo :: enum {
        \\    `enum: EnumInfo;
        \\}
        \\@rawDeclare   :: () -> Type;
        \\@rawDefine    :: (handle: Type, info: TypeInfo) -> Type;
        \\@rawFieldType :: ($T: Type, idx: i64) -> Type;
        \\
    ;
    var parser = try Parser.init(alloc, src);
    const root = try parser.parse();

    try std.testing.expect(root.data == .root);
    const decls = root.data.root.decls;
    try std.testing.expectEqual(@as(usize, 6), decls.len);

    const Found = struct {
        // A top-level `Name :: struct/enum {…}` parses to a `.struct_decl` /
        // `.enum_decl` node DIRECTLY (not wrapped in a const_decl); only the
        // `@` declarations are `.fn_decl`. Match on the shared `declName`.
        fn byName(ds: []const *Node, name: []const u8) ?*const Node {
            for (ds) |d| {
                if (d.data.declName()) |n| {
                    if (std.mem.eql(u8, n, name)) return d;
                }
            }
            return null;
        }
    };

    // Data types: struct / struct / enum, parsed as their decl nodes directly.
    const ev = Found.byName(decls, "VariantInfo") orelse return error.MissingDecl;
    try std.testing.expect(ev.data == .struct_decl);
    const ei = Found.byName(decls, "EnumInfo") orelse return error.MissingDecl;
    try std.testing.expect(ei.data == .struct_decl);
    const ti = Found.byName(decls, "TypeInfo") orelse return error.MissingDecl;
    try std.testing.expect(ti.data == .enum_decl);

    // The single `` `enum `` variant of TypeInfo. The backtick raw escape
    // stores the bare keyword as the variant name.
    const ed = ti.data.enum_decl;
    try std.testing.expectEqual(@as(usize, 1), ed.variant_names.len);
    try std.testing.expectEqualStrings("enum", ed.variant_names[0]);

    // Builtins: `@name :: (params) -> Ret;` parses as a `.fn_decl` whose body
    // is the `.intrinsic_expr` marker — the shape of the reflection builtins in
    // core.sx.
    for ([_][]const u8{ "@rawDeclare", "@rawDefine", "@rawFieldType" }) |bn| {
        const d = Found.byName(decls, bn) orelse return error.MissingDecl;
        try std.testing.expect(d.data == .fn_decl);
        try std.testing.expect(d.data.fn_decl.body.data == .intrinsic_expr);
        try std.testing.expect(d.data.fn_decl.return_type != null);
    }
}

// An `@extern()` with no `@abi` leaves `abi == .default`.
test "parser: @extern() alone leaves abi == .default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\puts :: (s: *u8) -> i32 @extern();
        \\
    ;
    var parser = try Parser.init(alloc, src);
    const root = try parser.parse();
    const decls = root.data.root.decls;
    try std.testing.expectEqual(@as(usize, 1), decls.len);
    try std.testing.expect(decls[0].data == .fn_decl);
    const fd = decls[0].data.fn_decl;
    try std.testing.expectEqual(ast.ExternExportModifier.extern_, fd.extern_export);
    try std.testing.expectEqual(ast.ABI.default, fd.abi);
}

// `@abi(.c)` parses standalone (no `@extern`/`@export`) on an
// ordinary function pointer / fn decl. And `@abi(.naked)` parses (naked-asm ABI).
test "parser: @abi(.c) and @abi(.naked) parse standalone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\cb :: () -> i64 @abi(.c) { 0; }
        \\nk :: () -> i64 @abi(.naked) { 0; }
        \\
    ;
    var parser = try Parser.init(alloc, src);
    const root = try parser.parse();
    const decls = root.data.root.decls;
    try std.testing.expectEqual(@as(usize, 2), decls.len);
    try std.testing.expect(decls[0].data == .fn_decl);
    try std.testing.expectEqual(ast.ABI.c, decls[0].data.fn_decl.abi);
    try std.testing.expectEqual(ast.ExternExportModifier.none, decls[0].data.fn_decl.extern_export);
    try std.testing.expect(decls[1].data == .fn_decl);
    try std.testing.expectEqual(ast.ABI.naked, decls[1].data.fn_decl.abi);
}

test "parser: @abi(.win64) states a convention of a function and a function type, and no struct layout or C-variadic tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, "Reset :: (kind: u32) -> void @abi(.win64);\nf :: () -> i64 @abi(.win64) { 0 }\n");
    const decls = (try parser.parse()).data.root.decls;
    try std.testing.expectEqual(ast.ABI.win64, decls[0].data.const_decl.value.data.function_type_expr.abi);
    try std.testing.expectEqual(ast.ABI.win64, decls[1].data.fn_decl.abi);

    for ([_]struct { src: [:0]const u8, msg: []const u8 }{
        .{ .src = "Guid :: struct @abi(.win64) { a: u32; }", .msg = "'@abi(.win64)' is a calling convention: a struct takes '@abi(.c)'" },
        .{ .src = "f :: (n: i32, ...) -> i64 @abi(.win64) @extern();", .msg = "a C-variadic '...' tail cannot use explicit ABI '.win64'; use '@abi(.c)' or omit it on an '@extern(…)' or '@export(…)'" },
        .{ .src = "F :: (n: i32, ...) -> i64 @abi(.win64);", .msg = "a C-variadic '...' tail cannot use explicit ABI '.win64'; use '@abi(.c)'" },
    }) |case| {
        var p = try Parser.init(alloc, case.src);
        try std.testing.expectError(error.ParseError, p.parse());
        try std.testing.expectEqualStrings(case.msg, p.err_msg.?);
    }
}

test "parser: a function's @abi and @export come in either order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_][:0]const u8{
        "f :: () -> i32 @abi(.c) @export() { 0 }",
        "f :: () -> i32 @export() @abi(.c) { 0 }",
    }) |src| {
        var p = try Parser.init(alloc, src);
        const fd = (try p.parse()).data.root.decls[0].data.fn_decl;
        try std.testing.expectEqual(ast.ABI.c, fd.abi);
        try std.testing.expectEqual(ast.ExternExportModifier.export_, fd.extern_export);
    }
}

test "parser: a bare extern or export is not a linkage attribute" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_][:0]const u8{
        "puts :: (s: *u8) -> i32 extern;",
        "f :: () -> i32 export { 0 }",
    }) |src| {
        var p = try Parser.init(alloc, src);
        try std.testing.expectError(error.ParseError, p.parse());
    }
}

// The `@abi(...)` slot PARSES on a STRUCT decl — `Name :: struct
// @extern(LIB) { … }`. The AST struct_decl carries the abi + the library
// handle in `extern_lib`, with the field list intact. Parse-only: the
// annotation carries no struct semantics (compiler-API types are VM-native).

// An ordinary struct (no binding) leaves `abi == .default` / `extern_lib == null`.
test "parser: plain struct leaves abi == .default, extern_lib == null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\Point :: struct { x: i64; y: i64; }
        \\
    ;
    var parser = try Parser.init(alloc, src);
    const root = try parser.parse();
    const decls = root.data.root.decls;
    try std.testing.expectEqual(@as(usize, 1), decls.len);
    try std.testing.expect(decls[0].data == .struct_decl);
    const sd = decls[0].data.struct_decl;
    try std.testing.expectEqual(ast.ABI.default, sd.abi);
    try std.testing.expect(sd.extern_lib == null);
}

// `Tuple(` is not a type constructor. In type position it parses as an
// ordinary parameterized name, not a `tuple_type_expr`.
test "parser: Tuple(A, B) in type position is not a tuple_type_expr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> Tuple(i64, i32) { 0 }");
    const root = try parser.parse();
    const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
    try std.testing.expect(rt.data != .tuple_type_expr);
}

// A bare `Tuple` not followed by `(` stays an ordinary identifier.
test "parser: bare Tuple (no paren) is an identifier, not a tuple type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> i64 { Tuple := 1; Tuple }");
    const root = try parser.parse();
    // Parses without error; the body references `Tuple` as a value name.
    try std.testing.expect(root.data.root.decls[0].data == .fn_decl);
}

// `.( )` is a plain parse error.
test "parser: .(a, b) is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { x := .(1, 2); }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "parser: Tuple(A, B).( ... ) is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { x := Tuple(i64, i64).(1, 2); }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

// The brace literal carries positional, named, and spread elements — the
// spread parses as a positional `spread_expr` init.
test "parser: .{ ..t, 3 } parses spread as a positional field init" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { x := .{ ..t, 3 }; }");
    const root = try parser.parse();
    const val = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0].data.var_decl.value.?;
    try std.testing.expect(val.data == .struct_literal);
    const fis = val.data.struct_literal.field_inits;
    try std.testing.expectEqual(@as(usize, 2), fis.len);
    try std.testing.expect(fis[0].name == null);
    try std.testing.expect(fis[0].value.data == .spread_expr);
    try std.testing.expect(!fis[0].was_shorthand);
}

// The bare-identifier shorthand records `was_shorthand` (self-typing keys
// the named-vs-positional rule on it).
test "parser: .{ x } shorthand records was_shorthand" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { s := .{ x }; }");
    const root = try parser.parse();
    const val = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0].data.var_decl.value.?;
    try std.testing.expect(val.data == .struct_literal);
    const fis = val.data.struct_literal.field_inits;
    try std.testing.expectEqual(@as(usize, 1), fis.len);
    try std.testing.expectEqualStrings("x", fis[0].name.?);
    try std.testing.expect(fis[0].was_shorthand);
}

// The failable result list is `-> (T, !)`; a bare trailing `!` after the value
// type is a parse error.
test "parser: bare `-> T !` is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> i64 ! { 0 }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

// Likewise `-> Tuple(A, B) !` — write `-> (A, B, !)`.
test "parser: bare `-> Tuple(A, B) !` is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> Tuple(i64, i32) !ParseErr { 0 }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

// `-> !` (void + error) stays a bare error_type_expr — the trailing-`!` fold
// must NOT double-wrap it.
test "parser: -> ! stays a bare error_type_expr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> ! { }");
    const root = try parser.parse();
    const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
    try std.testing.expect(rt.data == .error_type_expr);
}

// Bare-paren `-> (T, !)` is a SINGLE-value failable return: one value slot +
// a trailing error channel. Parses to a `(T, !)` tuple_type_expr —
// NOT a multi-return signature (only ≥2 value slots are `return_type_expr`).
test "parser: -> (T, !) is a single-value failable, not multi-return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> (i64, !) { 0 }");
    const root = try parser.parse();
    const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
    try std.testing.expect(rt.data == .tuple_type_expr);
    const fields = rt.data.tuple_type_expr.field_types;
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expect(fields[1].data == .error_type_expr);
}

// A bare-paren list with ≥2 VALUE slots is a MULTI-RETURN signature: it PARSES
// to its OWN `return_type_expr` node (a distinct thing from a positional product value).
// Its rejection OUTSIDE a return position is a RESOLVE-time diagnostic (see the
// corpus), not a parse error.
test "parser: bare-paren (A, B) parses to a return_type_expr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> (i64, i32) { 0 }");
    const root = try parser.parse();
    const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
    try std.testing.expect(rt.data == .return_type_expr);
    try std.testing.expectEqual(@as(usize, 2), rt.data.return_type_expr.field_types.len);
}

// A bare-paren tuple VALUE `(a, b)` is rejected — tuple values are annotated `.{...}`.
test "parser: bare-paren tuple value (a, b) is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { x := (1, 2); }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

// Bare-paren grouping `(a + b)` still works — single inner, no top-level comma.
test "parser: bare-paren grouping (a + b) still parses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> i64 { (1 + 2) }");
    const root = try parser.parse();
    try std.testing.expect(root.data.root.decls[0].data == .fn_decl);
}

// A closure-type alias `CB :: Closure(i32) -> i32;`
// parses. The const-decl RHS routes a `Closure(...)` head through the
// closure-type parse so the `-> R` tail is consumed. Node shape: a
// `const_decl` whose value is a `closure_type_expr` carrying the return type.
test "parser: closure-type alias in const-decl RHS parses to closure_type_expr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "CB :: Closure(i32) -> i32;");
    const root = try parser.parse();
    const cd = root.data.root.decls[0];
    try std.testing.expect(cd.data == .const_decl);
    const value = cd.data.const_decl.value;
    try std.testing.expect(value.data == .closure_type_expr);
    try std.testing.expectEqual(@as(usize, 1), value.data.closure_type_expr.param_types.len);
    try std.testing.expect(value.data.closure_type_expr.return_type != null);
}

// A NON-Closure call head followed by `->` errors: the magic is `Closure`'s
// alone, never an arbitrary call expression's.
test "parser: non-Closure call followed by '->' still fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "BAD :: foo(1) -> i32;");
    try std.testing.expectError(error.ParseError, parser.parse());
}

// `@context.extend name: Type = default;` parses at top level to a
// `.context_extend_decl` node carrying {name, name_span, type_expr,
// default_expr}; the `= default` clause may be ABSENT (default_expr == null —
// the collection pass rejects it, not the parser); and it
// declares no module-scope name (`declName` is null — the field lives in the
// program-global Context namespace).
test "parser: @context.extend parses to context_extend_decl" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\@context.extend ui: ?*i64 = null;
        \\@context.extend bare: i64;
        \\
    ;
    var parser = try Parser.init(alloc, src);
    const root = try parser.parse();
    const decls = root.data.root.decls;
    try std.testing.expectEqual(@as(usize, 2), decls.len);

    try std.testing.expect(decls[0].data == .context_extend_decl);
    const ce = decls[0].data.context_extend_decl;
    try std.testing.expectEqualStrings("ui", ce.name);
    try std.testing.expect(ce.type_expr.data == .optional_type_expr);
    try std.testing.expect(ce.default_expr != null);
    try std.testing.expect(ce.default_expr.?.data == .null_literal);
    try std.testing.expect(decls[0].data.declName() == null);

    const bare = decls[1].data.context_extend_decl;
    try std.testing.expectEqualStrings("bare", bare.name);
    try std.testing.expect(bare.default_expr == null);
}

// `@context.extend` is top-level-only — statement position is a parse error,
// not a generic expression-parse fallthrough.
test "parser: @context.extend rejected in statement position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\f :: () {
        \\    @context.extend x: i64 = 0;
        \\}
        \\
    ;
    var parser = try Parser.init(alloc, src);
    try std.testing.expectError(error.ParseError, parser.parse());
    try std.testing.expect(parser.err_msg != null);
    try std.testing.expect(std.mem.indexOf(u8, parser.err_msg.?, "top level") != null);
}

test "parser: private stamps struct fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\Box :: struct {
        \\    private secret: i64 = 0;
        \\    open: i64;
        \\    private a, b: i64 = 1;
        \\}
        \\
    ;
    var p = try Parser.init(alloc, src);
    const root = try p.parse();
    const sd = root.data.root.decls[0].data.struct_decl;
    try std.testing.expectEqual(@as(usize, 4), sd.field_names.len);
    try std.testing.expectEqual(ast.Visibility.private, sd.field_visibilities[0]);
    try std.testing.expectEqual(ast.Visibility.public, sd.field_visibilities[1]);
    try std.testing.expectEqual(ast.Visibility.private, sd.field_visibilities[2]);
    try std.testing.expectEqual(ast.Visibility.private, sd.field_visibilities[3]);
}

// A named struct declaration is the only field position `private` takes: an
// anonymous body — a field's inline struct, a type function's returned struct —
// is interned by shape and has no declaring file to answer to.
test "parser: private rejected on anonymous struct fields, methods, constants, union and runtime-class fields, enum cases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cases = [_]struct { src: [:0]const u8, want: []const u8 }{
        .{ .src = "S :: struct { private m :: (self: *S) -> i64 { return 0; } }", .want = "struct method or constant" },
        .{ .src = "S :: struct { private C :: 1; }", .want = "struct method or constant" },
        .{ .src = "S :: struct { private C: i64: 1; }", .want = "struct constant" },
        .{ .src = "S :: struct { x: struct { private q: i64; }; }", .want = "anonymous struct field" },
        .{ .src = "F :: ($T: Type) -> Type { return struct { private x: T; }; }", .want = "anonymous struct field" },
        .{ .src = "U :: union { private x: i64; }", .want = "union field" },
        .{ .src = "C :: @JniClass(\"pkg/C\") { private x: i64; }", .want = "runtime-class field" },
        .{ .src = "E :: enum { private A; B; }", .want = "enum case" },
    };
    for (cases) |c| {
        var p = try Parser.init(alloc, c.src);
        try std.testing.expectError(error.ParseError, p.parse());
        try std.testing.expect(p.err_msg != null);
        try std.testing.expect(std.mem.indexOf(u8, p.err_msg.?, c.want) != null);
    }
}

test "parser: @JniClass extends is one alias; implements is a pack" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p = try Parser.init(alloc, "C :: @JniClass(\"pkg/C\", extends = Super, implements = .[A, B]) {}\n");
    const rc = (try p.parse()).data.root.decls[0].data.runtime_class_decl;
    try std.testing.expectEqual(@as(usize, 3), rc.members.len);
    try std.testing.expectEqualStrings("Super", rc.members[0].extends);
    try std.testing.expectEqualStrings("A", rc.members[1].implements);
    try std.testing.expectEqualStrings("B", rc.members[2].implements);

    var one = try Parser.init(alloc, "C :: @JniClass(\"pkg/C\", implements = .[A]) {}\n");
    const rc1 = (try one.parse()).data.root.decls[0].data.runtime_class_decl;
    try std.testing.expectEqual(@as(usize, 1), rc1.members.len);
    try std.testing.expectEqualStrings("A", rc1.members[0].implements);

    const cases = [_]struct { src: [:0]const u8, want: []const u8 }{
        .{ .src = "C :: @JniClass(\"pkg/C\", implements = A) {}", .want = "'.[…]'" },
        .{ .src = "C :: @JniClass(\"pkg/C\", extends = .[A]) {}", .want = "type alias" },
        .{ .src = "C :: @JniClass(\"pkg/C\", extends = A, extends = B) {}", .want = "'extends' takes one type" },
        .{ .src = "C :: @JniClass(\"pkg/C\", implements = .[A], implements = .[B]) {}", .want = "'implements' takes one" },
    };
    for (cases) |c| {
        var fail = try Parser.init(alloc, c.src);
        try std.testing.expectError(error.ParseError, fail.parse());
        try std.testing.expect(fail.err_msg != null);
        try std.testing.expect(std.mem.indexOf(u8, fail.err_msg.?, c.want) != null);
    }
}

// `private` prefixes an identifier-headed module-scope declaration and stamps
// the node's visibility; every declaration kind takes it uniformly.
test "parser: private stamps module-scope declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\private Helper :: (x: i64) -> i64 { return x; }
        \\private State :: struct { n: i64; }
        \\private LIMIT :: 21;
        \\private counter : i64 = 0;
        \\private dep :: @import "dep.sx";
        \\private lifted :: use_me;
        \\pub_fn :: () -> i64 { return 0; }
        \\
    ;
    var p = try Parser.init(alloc, src);
    const root = try p.parse();
    const decls = root.data.root.decls;
    try std.testing.expectEqual(@as(usize, 7), decls.len);
    for (decls[0..6]) |d| try std.testing.expectEqual(ast.Visibility.private, d.visibility);
    try std.testing.expectEqual(ast.Visibility.public, decls[6].visibility);
    // Kind spot checks: the prefix reaches every declaration form.
    try std.testing.expect(decls[0].data == .const_decl or decls[0].data == .fn_decl);
    try std.testing.expect(decls[1].data == .struct_decl);
    try std.testing.expect(decls[4].data == .import_decl);
}

// `private` is a module-scope modifier only: statements inside function bodies
// reject it, and non-identifier top-level forms reject it with placement
// diagnostics.
test "parser: private rejected on locals and directive forms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cases = [_][:0]const u8{
        "f :: () { private x := 1; }",
        "private @import \"x.sx\";",
        "private impl P for T {}",
        "private inline if true { a :: 1; }",
        "private @run 1;",
    };
    for (cases) |src| {
        var p = try Parser.init(alloc, src);
        try std.testing.expectError(error.ParseError, p.parse());
    }
}

// Top-level `inline if` branches hold module-scope declarations after comptime
// flattening, so `private` stays legal there — but NOT inside a nested
// function body within the branch.
test "parser: private inside top-level inline if" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const ok_src =
        \\inline if true {
        \\    private tag :: () -> i64 { return 1; }
        \\} else {
        \\    private tag :: () -> i64 { return 2; }
        \\}
        \\
    ;
    var p = try Parser.init(alloc, ok_src);
    const root = try p.parse();
    try std.testing.expect(root.data == .root);

    const bad_src =
        \\inline if true {
        \\    outer :: () { private x :: 1; }
        \\}
        \\
    ;
    var p2 = try Parser.init(alloc, bad_src);
    try std.testing.expectError(error.ParseError, p2.parse());
}

fn parseErrMsg(alloc: std.mem.Allocator, src: [:0]const u8) ![]const u8 {
    var p = try Parser.init(alloc, src);
    try std.testing.expectError(error.ParseError, p.parse());
    return p.err_msg orelse return error.MissingMessage;
}

test "parser: `-` is infix wherever a left operand is complete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const infix = try parseBody(alloc, "f :: () -> i64 { a - b }");
    try std.testing.expectEqual(@as(usize, 1), infix.data.block.stmts.len);
    try std.testing.expect(infix.data.block.stmts[0].data == .binary_op);

    const split = try parseBody(alloc, "f :: () -> i64 { g(); -b }");
    try std.testing.expectEqual(@as(usize, 2), split.data.block.stmts.len);
    try std.testing.expect(split.data.block.stmts[0].data == .call);
    try std.testing.expect(split.data.block.stmts[1].data.unary_op.op == .negate);
}

// ---- Statement termination (specs §1: Spacing and terminators) ----
//
// These pin the positions that end a statement on their own — the `}` that
// closes the enclosing block, a block-form initializer's own `}`, the end of
// the file — and the report everywhere else.

fn parseBody(alloc: std.mem.Allocator, src: [:0]const u8) !*Node {
    var p = try Parser.init(alloc, src);
    const root = try p.parse();
    return root.data.root.decls[0].data.fn_decl.body;
}

test "parser: a `;` ends a statement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const body = try parseBody(alloc,
        \\f :: () -> i64 {
        \\    a := 1;
        \\    b : i64 = 2;
        \\    c :: 3;
        \\    g(a);
        \\    a = b + c;
        \\    if a == b { g(0) }
        \\    defer g(1);
        \\    return a;
        \\}
    );
    const stmts = body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 8), stmts.len);
    try std.testing.expect(stmts[0].data == .var_decl);
    try std.testing.expect(stmts[1].data == .var_decl);
    try std.testing.expect(stmts[2].data == .const_decl);
    try std.testing.expect(stmts[3].data == .call);
    try std.testing.expect(stmts[4].data == .assignment);
    try std.testing.expect(stmts[5].data == .if_expr);
    try std.testing.expect(stmts[6].data == .defer_stmt);
    try std.testing.expect(stmts[7].data == .return_expr);
}

// A mid-block statement that omits its `;` runs into the one below and the
// report names the terminator.
test "parser: a mid-block statement without its `;` is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_][:0]const u8{
        "f :: () -> i64 { a := 1\n g(a); 0 }",
        "f :: () -> i64 { g(a)\n defer h(); 0 }",
        "f :: () -> i64 { return 1\n 0 }",
    }) |src| {
        const msg = try parseErrMsg(alloc, src);
        try std.testing.expect(std.mem.indexOf(u8, msg, "expected ';'") != null);
    }
}

// The declaration forms a file is made of take the same `;`; the last one ends
// at the end of the file.
test "parser: a `;` ends a top-level declaration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p = try Parser.init(alloc,
        \\@import "modules/std.sx";
        \\TAU :: 6;
        \\seed : i64 = 1;
        \\puts :: (s: *u8) -> i32 @extern();
        \\add :: (a: i64, b: i64) -> i64 => a + b;
        \\main :: () -> i32 { 0 }
    );
    const decls = (try p.parse()).data.root.decls;
    try std.testing.expectEqual(@as(usize, 6), decls.len);
    try std.testing.expect(decls[0].data == .import_decl);
    try std.testing.expect(decls[1].data == .const_decl);
    try std.testing.expect(decls[2].data == .var_decl);
    try std.testing.expectEqual(ast.ExternExportModifier.extern_, decls[3].data.fn_decl.extern_export);
    try std.testing.expect(decls[4].data.fn_decl.is_arrow);
}

test "parser: `{ x }` and `{ x; }` leave the same block value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_][:0]const u8{
        "f :: () -> i32 { x }",
        "f :: () -> i32 { x; }",
    }) |src| {
        const body = try parseBody(alloc, src);
        try std.testing.expectEqual(@as(usize, 1), body.data.block.stmts.len);
        try std.testing.expect(body.data.block.produces_value);
    }
}

// A nested body classifies its own statements only. Each of these ends its
// INNER tail with a `;`-ended expression while the OUTER tail is a form that
// carries no value — a `::` binding, an assignment, a `defer`. The outer block
// must stay value-less: a nested tail that reclassified its enclosing statement
// would hand the position a void to bind.
test "parser: a nested tail never reclassifies the statement that encloses it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_][:0]const u8{
        // A local function whose body ends in a `;`-ended expression.
        "f :: () -> i32 {\nlocal :: () -> i32 { 42; }\n}",
        // A `::` binding to a block expression with a `;`-ended tail.
        "f :: () -> i32 {\nv :: { 1; }\n}",
        // An assignment whose RHS branches both end in `;`.
        "f :: () -> i32 {\nz = if c { 1; } else { 2; };\n}",
        // A match arm ending in a `;`-ended expression.
        "f :: () -> i32 {\nz = match s { case 0: 1; else: 2; };\n}",
        // A `for` arrow body — one statement parsed in place, not a block.
        "f :: () -> i32 {\ndefer { for xs => g(x); }\n}",
        // A `defer` whose braced body ends in a `;`-ended expression.
        "f :: () -> i32 {\ndefer { 1; }\n}",
    }) |src| {
        const body = try parseBody(alloc, src);
        try std.testing.expectEqual(@as(usize, 1), body.data.block.stmts.len);
        try std.testing.expect(!body.data.block.produces_value);
    }
}

// The other half of the isolation: the nested body still classifies ITSELF
// correctly — the local function's `42;` is that function's return value.
test "parser: an isolated nested body keeps its own tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const body = try parseBody(alloc, "f :: () -> i32 {\nlocal :: () -> i32 { 42; }\n}");
    const inner = body.data.block.stmts[0].data.fn_decl.body;
    try std.testing.expect(inner.data.block.produces_value);
}

test "parser: an operator continues an unterminated statement; another token is its missing `;`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const body = try parseBody(alloc, "f :: () -> i64 { v := a | b; v }");
    const stmts = body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 2), stmts.len);
    try std.testing.expectEqual(ast.BinaryOp.Op.bit_or, stmts[0].data.var_decl.value.?.data.binary_op.op);

    for ([_][:0]const u8{
        "f :: () -> i64 { x := a , b; 0 }",
        "f :: () -> i64 { x := a => b; 0 }",
        "f :: () -> i64 { x := a :: b; 0 }",
    }) |src| {
        const msg = try parseErrMsg(alloc, src);
        try std.testing.expect(std.mem.indexOf(u8, msg, "expected ';'") != null);
    }
}

test "parser: `else` continues the `if` it follows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const body = try parseBody(alloc,
        \\f :: () -> i64 {
        \\    if c {
        \\        1
        \\    }
        \\    else {
        \\        2
        \\    }
        \\}
    );
    try std.testing.expectEqual(@as(usize, 1), body.data.block.stmts.len);
    try std.testing.expect(body.data.block.stmts[0].data.if_expr.else_branch != null);
}

// Statements break, expressions chain. A bare scope block in STATEMENT
// position ends at its `}`; an expression that ends in a block does not.
test "parser: a bare scope block statement does not chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const broken = try parseBody(alloc,
        \\f :: () -> Color {
        \\    {
        \\        g()
        \\    }
        \\    .green
        \\}
    );
    try std.testing.expectEqual(@as(usize, 2), broken.data.block.stmts.len);
    try std.testing.expect(broken.data.block.stmts[0].data == .block);

    const chained = try parseBody(alloc,
        \\f :: () -> i64 {
        \\    vstack(1.0) {
        \\        g()
        \\    }
        \\        .show()
        \\}
    );
    try std.testing.expectEqual(@as(usize, 1), chained.data.block.stmts.len);
    try std.testing.expect(chained.data.block.stmts[0].data.call.callee.data == .field_access);
}

// A `return` takes its `;` with or without a value, in statement and in
// expression position.
test "parser: a `;` terminates a `return` with nothing to return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const body = try parseBody(alloc,
        \\f :: () -> void {
        \\    g();
        \\    return;
        \\}
    );
    const stmts = body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 2), stmts.len);
    try std.testing.expect(stmts[0].data == .call);
    try std.testing.expect(stmts[1].data.return_expr.value == null);

    // A `return` in expression position asks the same question, so the
    // statement after an early `then return;` is not the value it returns.
    const early = try parseBody(alloc,
        \\f :: (c: bool) -> void {
        \\    if c then return;
        \\    g();
        \\}
    );
    const early_stmts = early.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 2), early_stmts.len);
    try std.testing.expect(early_stmts[0].data.if_expr.then_branch.data.return_expr.value == null);
    try std.testing.expect(early_stmts[1].data == .call);

    // A value before the `;` still belongs to the `return`.
    const valued = try parseBody(alloc,
        \\f :: (c: bool) -> i64 {
        \\    if c then return 7;
        \\    9
        \\}
    );
    const valued_stmts = valued.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 2), valued_stmts.len);
    try std.testing.expect(valued_stmts[0].data.if_expr.then_branch.data.return_expr.value.?.data == .int_literal);
}

// Nothing follows the last declaration of a file for it to run into, so the
// end of the file ends it.
test "parser: the end of the file ends the last declaration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p = try Parser.init(alloc, "TAU :: 6;\nseed : i64\n");
    const decls = (try p.parse()).data.root.decls;
    try std.testing.expectEqual(@as(usize, 2), decls.len);
    try std.testing.expect(decls[0].data == .const_decl);
    try std.testing.expect(decls[1].data.var_decl.value.?.data == .default_value);
}

// `name : T;` is `name : T = @default;`.
test "parser: a typed declaration without a value holds the type's default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const body = try parseBody(alloc,
        \\f :: () -> void {
        \\    slot : i64;
        \\    g(slot);
        \\}
    );
    const stmts = body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 2), stmts.len);
    const vd = stmts[0].data.var_decl;
    try std.testing.expect(vd.type_annotation != null);
    try std.testing.expect(vd.value.?.data == .default_value);
    try std.testing.expect(stmts[1].data == .call);
}

// ---- Linkage attributes ----
//
// `@extern(LIB, "csym")` holds two optional slots, and the declaration's `;`
// follows the attribute.

test "parser: an @extern declaration is closed by its `;`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p = try Parser.init(alloc,
        \\puts :: (s: *u8) -> i32 @extern();
        \\LIMIT :: 9;
    );
    const decls = (try p.parse()).data.root.decls;
    try std.testing.expectEqual(@as(usize, 2), decls.len);
    try std.testing.expect(decls[0].data.fn_decl.extern_lib == null);
    try std.testing.expect(decls[0].data.fn_decl.extern_name == null);
    try std.testing.expect(decls[1].data == .const_decl);

    // Without the `;` the declaration below runs into the attribute, and the
    // report names the terminator.
    const merged = try parseErrMsg(alloc,
        \\puts :: (s: *u8) -> i32 @extern()
        \\LIMIT :: 9;
    );
    try std.testing.expect(std.mem.indexOf(u8, merged, "expected ';'") != null);

    var filled = try Parser.init(alloc, "puts :: (s: *u8) -> i32 @extern(C, \"puts\");\n");
    const bound = (try filled.parse()).data.root.decls[0].data.fn_decl;
    try std.testing.expectEqualStrings("C", bound.extern_lib.?);
    try std.testing.expectEqualStrings("puts", bound.extern_name.?);
}

test "parser: an @extern data global binds its lib and symbol slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p = try Parser.init(alloc,
        \\errno_loc : *i32 @extern();
        \\LIMIT :: 9;
    );
    const decls = (try p.parse()).data.root.decls;
    try std.testing.expectEqual(@as(usize, 2), decls.len);
    try std.testing.expect(decls[0].data.var_decl.is_extern);
    try std.testing.expect(decls[0].data.var_decl.extern_lib == null);
    try std.testing.expect(decls[0].data.var_decl.extern_name == null);
    try std.testing.expect(decls[1].data == .const_decl);

    var filled = try Parser.init(alloc, "errno_loc : *i32 @extern(libc, \"__error\");\n");
    const bound = (try filled.parse()).data.root.decls[0].data.var_decl;
    try std.testing.expectEqualStrings("libc", bound.extern_lib.?);
    try std.testing.expectEqualStrings("__error", bound.extern_name.?);
}

test "parser: @export binds a symbol and names no library" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p = try Parser.init(alloc, "seven :: () -> i64 @export(\"renamed_c\") { 7 }\n");
    const fd = (try p.parse()).data.root.decls[0].data.fn_decl;
    try std.testing.expect(fd.extern_lib == null);
    try std.testing.expectEqualStrings("renamed_c", fd.extern_name.?);
    try std.testing.expectEqual(@as(usize, 1), fd.body.data.block.stmts.len);

    const msg = try parseErrMsg(alloc, "seven :: () -> i64 @export(C, \"renamed_c\") { 7 }\n");
    try std.testing.expect(std.mem.indexOf(u8, msg, "'@export' takes an optional symbol name") != null);
}

test "parser: a struct's @abi and @extern bind its abi and lib" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p = try Parser.init(alloc, "Handle :: struct @abi(.c) @extern(compiler) { x: i64; }\n");
    const sd = (try p.parse()).data.root.decls[0].data.struct_decl;
    try std.testing.expectEqualStrings("compiler", sd.extern_lib.?);
    try std.testing.expectEqual(ast.ABI.c, sd.abi);
    try std.testing.expectEqual(@as(usize, 1), sd.field_names.len);
}

// ---- The binding layer ----
//
// `?!` is one token — postfix force-unwrap. Prefix `!` is `not`.

test "parser: after `;` a following `!a` is prefix `not`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const unwrap = try parseBody(alloc, "f :: (a: ?i64) -> i64 { a?! }");
    try std.testing.expect(unwrap.data.block.stmts[0].data == .force_unwrap);

    const split = try parseBody(alloc,
        \\f :: (a: bool) -> i64 {
        \\    a;
        \\    !a;
        \\    0
        \\}
    );
    try std.testing.expectEqual(@as(usize, 3), split.data.block.stmts.len);
    try std.testing.expect(split.data.block.stmts[0].data == .identifier);
    try std.testing.expectEqual(ast.UnaryOp.Op.not, split.data.block.stmts[1].data.unary_op.op);
}

test "parser: `a!` is a parse error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    _ = try parseErrMsg(alloc, "f :: (a: ?i64) -> i64 { a! }");
}

test "parser: `a ? !` is not unwrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    _ = try parseErrMsg(alloc, "f :: (a: ?i64) -> i64 { a ? ! }");
}

// The `;` is what makes the head a statement of its own and the brace group
// after it a scope block, whatever the head was: a type name, a type
// application, or a value call. Without it the brace juxtaposes.
test "parser: `;` cuts a statement off from the brace group after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const type_name = try parseBody(alloc,
        \\f :: () -> i64 {
        \\    Pair;
        \\    { g() }
        \\    0
        \\}
    );
    try std.testing.expectEqual(@as(usize, 3), type_name.data.block.stmts.len);
    try std.testing.expect(type_name.data.block.stmts[0].data == .identifier);
    try std.testing.expect(type_name.data.block.stmts[1].data == .block);

    const value_call = try parseBody(alloc,
        \\f :: () -> i64 {
        \\    mk();
        \\    { g() }
        \\    0
        \\}
    );
    try std.testing.expectEqual(@as(usize, 3), value_call.data.block.stmts.len);
    try std.testing.expect(value_call.data.block.stmts[0].data == .call);
    try std.testing.expect(value_call.data.block.stmts[1].data == .block);

    const type_app = try parseBody(alloc,
        \\f :: () -> i64 {
        \\    Box(i64);
        \\    { g() }
        \\    0
        \\}
    );
    try std.testing.expectEqual(@as(usize, 3), type_app.data.block.stmts.len);
    try std.testing.expect(type_app.data.block.stmts[0].data == .call);
    try std.testing.expect(type_app.data.block.stmts[1].data == .block);

    const aggregate = try parseBody(alloc,
        \\f :: () -> i64 {
        \\    Pair{ a = 1, b = 2 }
        \\}
    );
    try std.testing.expect(aggregate.data.block.stmts[0].data == .juxtaposition);

    const applied = try parseBody(alloc,
        \\f :: () -> i64 {
        \\    Box(i64){ v = 1 }
        \\}
    );
    try std.testing.expect(applied.data.block.stmts[0].data == .juxtaposition);

    const trailing = try parseBody(alloc,
        \\f :: () -> i64 {
        \\    vstack(8) { g() }
        \\}
    );
    const jx = trailing.data.block.stmts[0].data.juxtaposition;
    try std.testing.expect(jx.expr.data == .call);
    try std.testing.expect(!jx.has_header);
}

test "parser: `interface` is an erased contract, `constraint` a bound one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p = try Parser.init(alloc, "Show :: interface (T: Type) { fmt :: (self: *Self) -> T; }\n");
    try std.testing.expectEqual(ast.ProtocolKind.erased, (try p.parse()).data.root.decls[0].data.protocol_decl.kind);

    var bound = try Parser.init(alloc, "Ord :: constraint { less :: (self: *Self, other: Self) -> bool; }\n");
    try std.testing.expectEqual(ast.ProtocolKind.constraint, (try bound.parse()).data.root.decls[0].data.protocol_decl.kind);
}

// `protocol` is an ordinary identifier, so a declaration spelling it in the
// head slot is a plain binding of that name — never a contract.
test "parser: 'protocol' in the head slot is an ordinary identifier" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p = try Parser.init(alloc, "protocol :: 7;\nn :: protocol;\n");
    const decls = (try p.parse()).data.root.decls;
    try std.testing.expectEqual(@as(usize, 2), decls.len);
    try std.testing.expect(decls[0].data != .protocol_decl);
    try std.testing.expect(decls[1].data != .protocol_decl);

    var dead = try Parser.init(alloc, "Show :: protocol vtable { fmt :: (self: *Self) -> string; }\n");
    try std.testing.expectError(error.ParseError, dead.parse());
}

// Both head words are ordinary identifiers outside the `::`-head slot.
test "parser: the head words are ordinary identifiers elsewhere" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p = try Parser.init(alloc, "constraint :: 1;\ninterface :: constraint + 1;\n");
    const decls = (try p.parse()).data.root.decls;
    try std.testing.expectEqual(@as(usize, 2), decls.len);
    for (decls) |d| try std.testing.expect(d.data != .protocol_decl);
}

// A fixed form's own list keeps its literal separator.
test "parser: a fixed form's list still demands its `;`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // `@import c { … }` entries.
    _ = try parseErrMsg(alloc,
        \\c :: @import c {
        \\    @include "stdio.h"
        \\}
    );
    var c_ok = try Parser.init(alloc,
        \\c :: @import c {
        \\    @include "stdio.h";
        \\}
    );
    _ = try c_ok.parse();

    // Runtime-class members.
    _ = try parseErrMsg(alloc,
        \\NSString :: @ObjcClass("NSString") @extern() {
        \\    length :: (self: *Self) -> i32
        \\}
    );
}

// An arm body is an ordinary statement list, so every statement in it takes
// its `;` — the `case` below is a statement head, not a terminator.
test "parser: an arm's statements take their `;`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const body = try parseBody(alloc,
        \\f :: (v: i64) -> i64 {
        \\    match v {
        \\        case 1:
        \\            g();
        \\            10;
        \\        case 2: break;
        \\        case 3: |e| e;
        \\        else:
        \\            0
        \\    }
        \\}
    );
    const match = body.data.block.stmts[0].data.match_expr;
    try std.testing.expectEqual(@as(usize, 4), match.arms.len);
    try std.testing.expectEqual(@as(usize, 2), match.arms[0].body.data.block.stmts.len);
    try std.testing.expect(match.arms[1].is_break);
    try std.testing.expect(match.arms[3].pattern == null);

    // A statement that runs into the next `case` is missing its `;`.
    _ = try parseErrMsg(alloc, "f :: (v: i64) -> i64 { match v { case 1: 10 case 2: 20 } }");
}

// `else` followed by a `:` heads the default arm; every other `else` chains
// the `if` above it.
test "parser: a `:` separates a default arm from a chaining `else`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // An arm-final `if` with no `else` of its own: the `else:` below it is the
    // default arm, not that `if`'s branch.
    const body = try parseBody(alloc,
        \\f :: (v: i64) -> i64 {
        \\    n := 0;
        \\    match v {
        \\        case 1:
        \\            if n == 0 {
        \\                n = 1;
        \\            }
        \\        else:
        \\            n = 3;
        \\    }
        \\    n
        \\}
    );
    const match = body.data.block.stmts[1].data.match_expr;
    try std.testing.expectEqual(@as(usize, 2), match.arms.len);
    try std.testing.expect(match.arms[0].body.data.block.stmts[0].data.if_expr.else_branch == null);
    try std.testing.expect(match.arms[1].pattern == null);

    // The arm-final `if` DOES take a chaining `else`, and `else:` still opens
    // the default arm after it.
    const chained_arm = try parseBody(alloc,
        \\f :: (v: i64) -> i64 {
        \\    n := 0;
        \\    match v {
        \\        case 1:
        \\            if n == 0 {
        \\                n = 1;
        \\            }
        \\            else {
        \\                n = 2;
        \\            }
        \\        else:
        \\            n = 3;
        \\    }
        \\    n
        \\}
    );
    const chained_match = chained_arm.data.block.stmts[1].data.match_expr;
    try std.testing.expectEqual(@as(usize, 2), chained_match.arms.len);
    try std.testing.expect(chained_match.arms[0].body.data.block.stmts[0].data.if_expr.else_branch != null);
    try std.testing.expect(chained_match.arms[1].pattern == null);
}

test "parser: an `@` function declaration is its signature, with an intrinsic body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\@vaArg :: ($T: Type, list: *@VaList) -> T;
        \\@vaEnd :: (list: *@VaList);
    );
    const root = try parser.parse();
    const decls = root.data.root.decls;
    try std.testing.expectEqual(@as(usize, 2), decls.len);

    const arg = decls[0].data.fn_decl;
    try std.testing.expectEqualStrings("@vaArg", arg.name);
    try std.testing.expect(arg.body.data == .intrinsic_expr);
    try std.testing.expectEqual(@as(usize, 2), arg.params.len);
    try std.testing.expect(arg.return_type != null);

    // An omitted return annotation is sx's canonical void.
    const end = decls[1].data.fn_decl;
    try std.testing.expectEqualStrings("@vaEnd", end.name);
    try std.testing.expect(end.body.data == .intrinsic_expr);
    try std.testing.expect(end.return_type == null);
}

test "parser: an `@` function declaration takes no arrow body, ABI, or linkage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][:0]const u8{
        "@f :: (n: i32) -> i32 => n;",
        "@f :: (n: i32) -> i32 @abi(.c);",
        "@f :: (n: i32) -> i32 @extern();",
        "@f :: (n: i32) -> i32 @export();",
    }) |src| {
        var p = try Parser.init(alloc, src);
        try std.testing.expectError(error.ParseError, p.parse());
    }
}

test "parser: an `@` function declaration takes a block body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "@f :: (n: i32) -> i32 { return n; }");
    const root = try parser.parse();
    const fd = root.data.root.decls[0].data.fn_decl;
    try std.testing.expectEqualStrings("@f", fd.name);
    try std.testing.expect(fd.body.data == .block);
    try std.testing.expect(!fd.is_arrow);
}

test "parser: a plain bodyless signature is a function-type alias" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "Fn :: (list: *i32) -> i32;");
    const root = try parser.parse();
    try std.testing.expect(root.data.root.decls[0].data != .fn_decl);
}

test "parser: a `...` tail sets the signature flag and binds no parameter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\one :: (n: i32, ...) -> i64 @abi(.c) { 0 }
        \\zero :: (...) -> i64 @abi(.c) { 0 }
        \\imported :: (fmt: [*:0]u8, ...) -> i32 @extern();
    );
    const root = try parser.parse();
    const decls = root.data.root.decls;

    const one = decls[0].data.fn_decl;
    try std.testing.expect(one.is_c_variadic);
    try std.testing.expectEqual(@as(usize, 1), one.params.len);

    // Zero fixed parameters is an ordinary count, not a separate case.
    const zero = decls[1].data.fn_decl;
    try std.testing.expect(zero.is_c_variadic);
    try std.testing.expectEqual(@as(usize, 0), zero.params.len);

    const imported = decls[2].data.fn_decl;
    try std.testing.expect(imported.is_c_variadic);
    try std.testing.expectEqual(@as(usize, 1), imported.params.len);
}

test "parser: a tail takes sx's ordinary trailing comma" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\one :: (n: i32, ...,) -> i64 @abi(.c) { 0 }
        \\zero :: (...,) -> i64 @abi(.c) { 0 }
    );
    const root = try parser.parse();
    try std.testing.expect(root.data.root.decls[0].data.fn_decl.is_c_variadic);
    try std.testing.expect(root.data.root.decls[1].data.fn_decl.is_c_variadic);
}

test "parser: a tail is legal only on an effective-C signature" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][:0]const u8{
        "f :: (n: i32, ...) -> i32 { 0 }", // default convention
        "f :: (n: i32, ...) -> i32 @abi(.naked) { 0 }",
        "f :: (n: i32, ..., x: i32) -> i32 @abi(.c) { 0 }", // not the last entry
        "f :: (n: i32, ..args: []i32, ...) -> i32 @abi(.c) { 0 }", // two tails
        "@f :: (n: i32, ...) -> i32;",
    }) |src| {
        var p = try Parser.init(alloc, src);
        try std.testing.expectError(error.ParseError, p.parse());
    }
}

test "parser: a named variadic form does not set the C-tail flag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\pack :: (..$args) -> i64 { 0 }
        \\slice :: (n: i32, ..xs: []i32) -> i64 { 0 }
    );
    const root = try parser.parse();
    const pack = root.data.root.decls[0].data.fn_decl;
    try std.testing.expect(!pack.is_c_variadic);
    try std.testing.expectEqual(@as(usize, 1), pack.params.len);
    try std.testing.expect(pack.params[0].is_variadic);

    const slice = root.data.root.decls[1].data.fn_decl;
    try std.testing.expect(!slice.is_c_variadic);
    try std.testing.expectEqual(@as(usize, 2), slice.params.len);
    try std.testing.expect(slice.params[1].is_variadic);
}

// `..` opens a named variadic form, so one with no name after it is refused as
// that form.
test "parser: a two-dot parameter list is not a tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: (n: i32, ..) -> i32 @abi(.c) { 0 }");
    try std.testing.expectError(error.ParseError, parser.parse());
    try std.testing.expectEqualStrings("expected parameter name", parser.err_msg.?);
}

test "parser: a function type carries the `...` tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\Callback :: (fixed: i32, ...) -> i64 @abi(.c);
        \\Zero :: (...) -> i64 @abi(.c);
        \\Comma :: (fixed: i32, ...,) -> i64 @abi(.c);
        \\Fixed :: (fixed: i32) -> i64 @abi(.c);
    );
    const root = try parser.parse();
    const decls = root.data.root.decls;

    const callback = decls[0].data.const_decl.value.data.function_type_expr;
    try std.testing.expect(callback.is_c_variadic);
    try std.testing.expectEqual(ast.ABI.c, callback.abi);
    try std.testing.expectEqual(@as(usize, 1), callback.param_types.len);

    // Zero fixed parameters is an ordinary count, not a separate case.
    const zero = decls[1].data.const_decl.value.data.function_type_expr;
    try std.testing.expect(zero.is_c_variadic);
    try std.testing.expectEqual(@as(usize, 0), zero.param_types.len);

    try std.testing.expect(decls[2].data.const_decl.value.data.function_type_expr.is_c_variadic);
    try std.testing.expect(!decls[3].data.const_decl.value.data.function_type_expr.is_c_variadic);
}

test "parser: a function type's tail requires @abi(.c)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][:0]const u8{
        "F :: (n: i32, ...) -> i64;",
        "F :: (n: i32, ...) -> i64 @abi(.naked);",
        "F :: (n: i32, ..., x: i32) -> i64 @abi(.c);", // not the last entry
        "F :: (..., ...) -> i64 @abi(.c);", // two tails
    }) |src| {
        var p = try Parser.init(alloc, src);
        try std.testing.expectError(error.ParseError, p.parse());
    }
}

// Without a `->` the parens are a grouping, the void type, or a result list —
// a `..` there is the pack spread and keeps its own path.
test "parser: the tail arm leaves grouping, void and pack spreads alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\Grouped :: (n: (i64)) -> i64;
        \\Voided :: (n: ()) -> i64;
        \\Spread :: (..Ts) -> i64;
    );
    const root = try parser.parse();
    const decls = root.data.root.decls;

    const grouped = decls[0].data.const_decl.value.data.function_type_expr;
    try std.testing.expect(!grouped.is_c_variadic);
    try std.testing.expectEqualStrings("i64", grouped.param_types[0].data.type_expr.name);

    const voided = decls[1].data.const_decl.value.data.function_type_expr;
    try std.testing.expect(!voided.is_c_variadic);
    try std.testing.expectEqualStrings("void", voided.param_types[0].data.type_expr.name);

    const spread = decls[2].data.const_decl.value.data.function_type_expr;
    try std.testing.expect(!spread.is_c_variadic);
    try std.testing.expectEqual(@as(usize, 1), spread.param_types.len);
    try std.testing.expect(spread.param_types[0].data == .spread_expr);
}

test "parser: @abi(...) alone is a convention, not a body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\Alias :: (n: i32) -> i64 @abi(.c);
        \\defined :: (n: i32) -> i64 @abi(.c) { 0 }
        \\imported :: (n: i32) -> i64 @abi(.c) @extern();
    );
    const root = try parser.parse();
    const decls = root.data.root.decls;
    try std.testing.expect(decls[0].data.const_decl.value.data == .function_type_expr);
    try std.testing.expect(decls[1].data == .fn_decl);
    try std.testing.expect(decls[2].data == .fn_decl);
}

// Reads each name back from its recorded start:
// `source[start .. start + name.len] == name`. Raw names hold — a token's start
// excludes the backtick — but a renamed `_` field does not, so those are
// asserted at their own site.
fn expectNameStarts(src: [:0]const u8, names: []const []const u8, starts: []const u32) !void {
    try std.testing.expectEqual(names.len, starts.len);
    for (names, starts) |name, start| {
        if (start == ast.no_source_start) continue;
        try std.testing.expectEqualStrings(name, src[start .. start + name.len]);
    }
}

test "struct field name starts point at each field's spelling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 =
        \\Rec :: struct {
        \\    plain: i32;
        \\    `i2: i64;
        \\}
    ;
    var parser = try Parser.init(arena.allocator(), src);
    const root = try parser.parse();
    const sd = root.data.root.decls[0].data.struct_decl;
    try std.testing.expectEqual(@as(usize, 2), sd.field_names.len);
    try expectNameStarts(src, sd.field_names, sd.field_name_starts);
}

test "a grouped field records every name in source order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 = "Point :: struct { x, y, z: f32; }";
    var parser = try Parser.init(arena.allocator(), src);
    const root = try parser.parse();
    const sd = root.data.root.decls[0].data.struct_decl;
    try expectNameStarts(src, sd.field_names, sd.field_name_starts);
    try std.testing.expectEqual(@as(usize, 3), sd.field_name_starts.len);
    try std.testing.expect(sd.field_name_starts[0] < sd.field_name_starts[1]);
    try std.testing.expect(sd.field_name_starts[1] < sd.field_name_starts[2]);
}

test "a '_' field's start is the '_' token under its renamed name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 = "Holes :: struct { _, x: i32; }";
    var parser = try Parser.init(arena.allocator(), src);
    const root = try parser.parse();
    const sd = root.data.root.decls[0].data.struct_decl;
    try std.testing.expectEqual(@as(usize, 2), sd.field_name_starts.len);
    try std.testing.expectEqualStrings("_0", sd.field_names[0]);
    try std.testing.expectEqualStrings("_", src[sd.field_name_starts[0] .. sd.field_name_starts[0] + 1]);
    try std.testing.expectEqualStrings("x", src[sd.field_name_starts[1] .. sd.field_name_starts[1] + 1]);
}

test "enum variant name starts point at each variant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 =
        \\Kind :: enum {
        \\    none;
        \\    tagged: i32;
        \\    fixed = 7;
        \\}
    ;
    var parser = try Parser.init(arena.allocator(), src);
    const root = try parser.parse();
    const ed = root.data.root.decls[0].data.enum_decl;
    try std.testing.expectEqual(@as(usize, 3), ed.variant_names.len);
    try expectNameStarts(src, ed.variant_names, ed.variant_name_starts);
}

// An `=` before a variant's `:` is its tag; one after its payload type is the
// payload's default.
test "an enum variant's payload default follows its type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\Shape :: enum {
        \\    circle: f32;
        \\    square: f32 = 1.5;
        \\    raw: [4]u8 = ---;
        \\    fixed = 7 : i32 = 2;
        \\    none;
        \\}
    );
    const ed = (try parser.parse()).data.root.decls[0].data.enum_decl;
    try std.testing.expectEqual(@as(usize, 5), ed.variant_defaults.len);
    try std.testing.expect(ed.variant_defaults[0] == null);
    try std.testing.expect(ed.variant_defaults[1].?.data == .float_literal);
    try std.testing.expect(ed.variant_defaults[2].?.data == .undef_literal);
    try std.testing.expectEqual(@as(i64, 2), ed.variant_defaults[3].?.data.int_literal.value);
    try std.testing.expectEqual(@as(i64, 7), ed.variant_values[3].?.data.int_literal.value);
    try std.testing.expect(ed.variant_defaults[4] == null);
}

test "error tag name starts point at each tag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 = "ParseErr :: error { BadDigit; Overflow };";
    var parser = try Parser.init(arena.allocator(), src);
    const root = try parser.parse();
    const esd = root.data.root.decls[0].data.error_set_decl;
    try std.testing.expectEqual(@as(usize, 2), esd.tag_names.len);
    try expectNameStarts(src, esd.tag_names, esd.tag_name_starts);
}

test "an anonymous union field has no source start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 =
        \\Payload :: union {
        \\    struct { x, y: f32; };
        \\    b: i64;
        \\}
    ;
    var parser = try Parser.init(arena.allocator(), src);
    const root = try parser.parse();
    const ud = root.data.root.decls[0].data.union_decl;
    try std.testing.expectEqualStrings("__anon_0", ud.field_names[0]);
    try std.testing.expectEqual(ast.no_source_start, ud.field_name_starts[0]);
    try expectNameStarts(src, ud.field_names, ud.field_name_starts);
}

test "empty member lists have empty name-start arrays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\S :: struct {}
        \\E :: enum {}
        \\U :: union {}
    );
    const decls = (try parser.parse()).data.root.decls;
    try std.testing.expectEqual(@as(usize, 0), decls[0].data.struct_decl.field_name_starts.len);
    try std.testing.expectEqual(@as(usize, 0), decls[1].data.enum_decl.variant_name_starts.len);
    try std.testing.expectEqual(@as(usize, 0), decls[2].data.union_decl.field_name_starts.len);
}

test "a struct-body typed constant adds no field name start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 =
        \\Limits :: struct {
        \\    MAX: i32: 10;
        \\    x: i32;
        \\}
    ;
    var parser = try Parser.init(arena.allocator(), src);
    const root = try parser.parse();
    const sd = root.data.root.decls[0].data.struct_decl;
    try std.testing.expectEqual(@as(usize, 1), sd.field_names.len);
    try expectNameStarts(src, sd.field_names, sd.field_name_starts);
}

test "spread member retains its span alongside explicit field name starts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 =
        \\Base :: struct { a: i32; }
        \\Derived :: struct {
        \\    ..Base;
        \\    b: i64;
        \\}
    ;
    var parser = try Parser.init(arena.allocator(), src);
    const root = try parser.parse();
    const sd = root.data.root.decls[1].data.struct_decl;
    try std.testing.expectEqual(@as(usize, 2), sd.field_names.len);
    try std.testing.expect(sd.field_types[0].?.data == .spread_expr);
    try std.testing.expectEqualStrings("..", src[sd.field_name_starts[0]..][0..2]);
    try expectNameStarts(src, sd.field_names[1..], sd.field_name_starts[1..]);
}

test "a struct field written `name := value` holds its default and no type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 =
        \\S :: struct {
        \\    count := 3;
        \\    size: i64 = 4;
        \\}
    ;
    var parser = try Parser.init(arena.allocator(), src);
    const root = try parser.parse();
    const sd = root.data.root.decls[0].data.struct_decl;
    try std.testing.expectEqualStrings("count", sd.field_names[0]);
    try std.testing.expect(sd.field_types[0] == null);
    try std.testing.expectEqual(@as(i64, 3), sd.field_defaults[0].?.data.int_literal.value);
    try std.testing.expect(sd.field_types[1] != null);
    try expectNameStarts(src, sd.field_names, sd.field_name_starts);
}

test "`:=` after a group of field names is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "S :: struct { a, b := 0; }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "parser: last struct member may omit `;`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_][:0]const u8{
        "S :: struct { y: i32 }",
        "S :: struct { y: i32; }",
    }) |src| {
        var parser = try Parser.init(alloc, src);
        const root = try parser.parse();
        try std.testing.expectEqual(@as(usize, 1), root.data.root.decls[0].data.struct_decl.field_names.len);
    }
}

test "parser: missing `;` between struct members is `expected ';'`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msg = try parseErrMsg(alloc, "S :: struct { x: i32 y: i32 }");
    try std.testing.expect(std.mem.indexOf(u8, msg, "expected ';'") != null);
}

test "parser: last spread member may omit `;`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_][:0]const u8{
        "S :: struct { ..Base }",
        "S :: struct { ..Base; }",
    }) |src| {
        var parser = try Parser.init(alloc, src);
        const root = try parser.parse();
        try std.testing.expectEqual(@as(usize, 1), root.data.root.decls[0].data.struct_decl.field_types.len);
    }
}

test "parser: missing `;` between spread members is `expected ';'`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msg = try parseErrMsg(alloc, "S :: struct { ..Base ..Other }");
    try std.testing.expect(std.mem.indexOf(u8, msg, "expected ';'") != null);
}

test "parser: unknown at-name in a struct uses the ordinary member diagnostic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const msg = try parseErrMsg(alloc, "S :: struct { @using Base; }");
    const unknown = try parseErrMsg(alloc, "S :: struct { @unknown Base; }");
    try std.testing.expectEqualStrings(unknown, msg);
}

test "parser: private cannot decorate a spread member" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msg = try parseErrMsg(arena.allocator(), "S :: struct { private ..Base; }");
    try std.testing.expectEqualStrings("'private' is not allowed on a spread member", msg);
}

test "parser: last struct-body constant may omit `;`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_][:0]const u8{
        "S :: struct { N :: 1 }",
        "S :: struct { N :: 1; }",
        "S :: struct { N: i64: 1 }",
        "S :: struct { N: i64: 1; }",
    }) |src| {
        var parser = try Parser.init(alloc, src);
        const root = try parser.parse();
        try std.testing.expectEqual(@as(usize, 1), root.data.root.decls[0].data.struct_decl.constants.len);
    }
}

test "parser: missing `;` between struct-body constants is `expected ';'`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_][:0]const u8{
        "S :: struct { N :: 1 M :: 2 }",
        "S :: struct { N: i64: 1 M: i64: 2 }",
    }) |src| {
        const msg = try parseErrMsg(alloc, src);
        try std.testing.expect(std.mem.indexOf(u8, msg, "expected ';'") != null);
    }
}

test "parser: last union field may omit `;`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_][:0]const u8{
        "U :: union { a: i64 }",
        "U :: union { a: i64; }",
        "U :: union { struct { x: i64 } }",
        "U :: union { struct { x: i64; } }",
        "U :: union { struct { x: i64; }; }",
    }) |src| {
        var parser = try Parser.init(alloc, src);
        const root = try parser.parse();
        try std.testing.expectEqual(@as(usize, 1), root.data.root.decls[0].data.union_decl.field_names.len);
    }
}

test "parser: missing `;` between union fields is `expected ';'`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const msg = try parseErrMsg(alloc, "U :: union { a: i64 b: i32; }");
    try std.testing.expect(std.mem.indexOf(u8, msg, "expected ';'") != null);
}

test "parser: enum variants are `;`-separated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "E :: enum { a b c }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "parser: struct literals stay comma-separated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const body = try parseBody(alloc, "f :: () { p := .{ a = 1, b = 2 }; }");
    try std.testing.expectEqual(@as(usize, 1), body.data.block.stmts.len);
    try std.testing.expect(body.data.block.stmts[0].data == .var_decl);
}

test "parser: a for-capture type may contain a brace group" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const body = try parseBody(alloc,
        \\f :: () {
        \\    for x: struct { a: i64; } in items { }
        \\    for p: Pair(struct { a: i64; }, i64) in ps { }
        \\}
    );
    try std.testing.expectEqual(@as(usize, 2), body.data.block.stmts.len);
    const first = body.data.block.stmts[0].data.for_expr;
    try std.testing.expectEqual(@as(usize, 1), first.captures.len);
    try std.testing.expect(first.captures[0].type_annotation != null);
    try std.testing.expect(first.captures[0].type_annotation.?.data == .struct_decl);
    const second = body.data.block.stmts[1].data.for_expr;
    try std.testing.expectEqual(@as(usize, 1), second.captures.len);
    try std.testing.expect(second.captures[0].type_annotation != null);
    try std.testing.expect(second.captures[0].type_annotation.?.data == .parameterized_type_expr);
}

// A bodyless signature inside an `@` struct body is an intrinsic method: a
// `.fn_decl` in `methods` with the `.intrinsic_expr` body.
test "parser: bodyless member of an `@` struct parses as an intrinsic method" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\@Handle :: struct {
        \\    addLinkFlag :: (self: *@Handle, flag: [:0]u8);
        \\    isMacos :: (self: *@Handle) -> bool;
        \\    plain :: (self: *@Handle) -> i32 { 1 }
        \\}
        \\
    ;
    var parser = try Parser.init(alloc, src);
    const root = try parser.parse();
    const decls = root.data.root.decls;
    try std.testing.expectEqual(@as(usize, 1), decls.len);
    try std.testing.expect(decls[0].data == .struct_decl);
    const sd = decls[0].data.struct_decl;
    try std.testing.expectEqual(@as(usize, 3), sd.methods.len);

    const add = sd.methods[0].data.fn_decl;
    try std.testing.expectEqualStrings("addLinkFlag", add.name);
    try std.testing.expect(add.body.data == .intrinsic_expr);
    try std.testing.expectEqual(@as(usize, 2), add.params.len);

    const mac = sd.methods[1].data.fn_decl;
    try std.testing.expectEqualStrings("isMacos", mac.name);
    try std.testing.expect(mac.body.data == .intrinsic_expr);
    try std.testing.expect(mac.return_type != null);

    try std.testing.expect(sd.methods[2].data.fn_decl.body.data != .intrinsic_expr);
}

test "parser: a juxtaposed spread retains its operand and source span" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = "f :: () { x := mod.Box(i32){ ..make(), value = 3 }; }";
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const value = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0].data.var_decl.value.?;
    const jx = value.data.juxtaposition;
    try std.testing.expect(jx.expr.data == .call);
    const items = jx.block.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    const spread = items[0];
    try std.testing.expect(spread.data.spread_expr.operand.data == .call);
    try std.testing.expectEqualStrings("..make()", source[spread.span.start..spread.span.end]);
    try std.testing.expect(items[1].data == .assignment);
}

test "scope bodies retain declarations and qualified impl heads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\geo :: scope {
        \\    axes :: scope { X :: 0; }
        \\    @import "modules/std.sx";
        \\    impl http.TlsAcceptor for MyServer {}
        \\    impl P for geo.Vec2 {}
        \\}
    ;
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const scope = root.data.root.decls[0].data.scope_decl;
    try std.testing.expectEqualStrings("geo", scope.name);
    try std.testing.expectEqualStrings("geo", source[scope.name_span.start..scope.name_span.end]);
    try std.testing.expectEqual(@as(usize, 4), scope.decls.len);
    const nested = scope.decls[0].data.scope_decl;
    try std.testing.expectEqualStrings("axes", nested.name);
    try std.testing.expectEqualStrings("X", nested.decls[0].data.const_decl.name);
    try std.testing.expect(scope.decls[1].data == .import_decl);
    try std.testing.expectEqualStrings("http.TlsAcceptor", scope.decls[2].data.impl_block.protocol_name);
    try std.testing.expectEqualStrings("MyServer", scope.decls[2].data.impl_block.target_type);
    try std.testing.expectEqualStrings("P", scope.decls[3].data.impl_block.protocol_name);
    try std.testing.expectEqualStrings("geo.Vec2", scope.decls[3].data.impl_block.target_type);
}

test "module inline branches and loop bodies retain scope placement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\inline if true {
        \\    inline for T in .[i32] { geo :: scope { X :: T; } }
        \\} else { fallback :: scope {} }
        \\inline for T in .[i32] => arrows :: scope {}
    );
    const root = try parser.parse();
    const branch = root.data.root.decls[0].data.if_expr;
    const loop = branch.then_branch.data.block.stmts[0].data.for_expr;
    try std.testing.expect(loop.body.data.block.stmts[0].data == .scope_decl);
    try std.testing.expect(branch.else_branch.?.data.block.stmts[0].data == .scope_decl);
    try std.testing.expect(root.data.root.decls[1].data.for_expr.body.data == .scope_decl);
}

test "spreads retain import kinds and path segments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\..@import "modules/std.sx";
        \\..@import c { @include "stdint.h"; };
        \\..geo.scope;
        \\n :: @import "named.sx";
    );
    const root = try parser.parse();
    const decls = root.data.root.decls;
    const imported = decls[0].data.spread_decl.source.data.import_decl;
    try std.testing.expectEqualStrings("modules/std.sx", imported.path);
    try std.testing.expect(imported.name == null);
    const c = decls[1].data.spread_decl.source.data.c_import_decl;
    try std.testing.expectEqualStrings("stdint.h", c.includes[0]);
    try std.testing.expect(c.name == null);
    const path_node = decls[2].data.spread_decl.source;
    const path = path_node.data.field_access;
    try std.testing.expectEqualStrings("geo", path.object.data.identifier.name);
    try std.testing.expectEqualStrings("scope", path.field);
    try std.testing.expectEqual(@as(u32, "geo.scope".len), path_node.span.end - path_node.span.start);
    try std.testing.expectEqualStrings("n", decls[3].data.import_decl.name.?);
}

test "a scope spread operand is a path rather than an expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "..geo();");
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "parse @test declarations and options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(),
        \\@test("basic") { x := 1; }
        \\@test("comptime parity", stage = .both, checkLeaks = false, serial = true, skip = "wip") { }
        \\@test("comptime only", stage = .comptime) { }
    );
    const root = try parser.parse();
    const decls = root.data.root.decls;
    try std.testing.expectEqual(@as(usize, 3), decls.len);

    const t0 = decls[0].data.test_decl;
    try std.testing.expectEqualStrings("basic", t0.name);
    try std.testing.expectEqual(ast.TestStage.runtime, t0.stage);
    try std.testing.expect(t0.check_leaks);
    try std.testing.expect(!t0.serial);
    try std.testing.expect(t0.skip == null);

    const t1 = decls[1].data.test_decl;
    try std.testing.expectEqualStrings("comptime parity", t1.name);
    try std.testing.expectEqual(ast.TestStage.both, t1.stage);
    try std.testing.expect(!t1.check_leaks);
    try std.testing.expect(t1.serial);
    try std.testing.expectEqualStrings("wip", t1.skip.?);

    const t2 = decls[2].data.test_decl;
    try std.testing.expectEqual(ast.TestStage.comptime_, t2.stage);
}

test "reject private @test and invalid @test options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bad_cases = [_][:0]const u8{
        "private @test(\"x\") {}",
        "@test(\"x\", unknown = true) {}",
        "@test(\"x\", stage = .bogus) {}",
        "@test(\"x\", stage = .runtime, stage = .both) {}",
        "@test(\"x\", checkLeaks = 1) {}",
    };
    for (bad_cases) |src| {
        var parser = try Parser.init(arena.allocator(), src);
        try std.testing.expectError(error.ParseError, parser.parse());
    }
}
