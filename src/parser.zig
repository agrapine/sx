const std = @import("std");
const sxlex = @import("sxlex");
const Token = sxlex.token.Token;
const Tag = sxlex.token.Tag;
const lexer = sxlex.lexer;
const token_list = sxlex.token_list;
const TokenList = token_list.TokenList;
const Index = token_list.Index;
const ast = @import("ast.zig");
const contracts = @import("contracts.zig");
const cpu_features = @import("cpu_features.zig");
const Node = ast.Node;
const Type = @import("types.zig").Type;
const errors = @import("errors.zig");
const print = @import("print.zig");
const unescape = @import("unescape.zig");

const Placement = enum { module, local };

const named_aggregate_dot_msg = "a named aggregate literal places '{' directly after its type";

/// A statement header's claim on the brace group written at `depth`.
const Header = struct {
    kind: Kind,
    depth: u32,

    const Kind = enum { if_condition, while_condition, for_header, match_subject, push_context };
};

const TypeBodyName = struct {
    name: []const u8,
    /// The name was declared with the backtick raw escape.
    is_raw: bool,
};

/// A dotted name in type position, its parts joined into one name.
const QualifiedName = struct {
    name: []const u8,
    /// The last part was written with the backtick raw escape.
    is_raw: bool,
    /// The backtick raw escape of each part before the last, in order.
    qualifier_is_raw: []const bool,
};

/// The name after a `.`.
const Member = struct {
    name: []const u8,
    /// The name was written with the backtick raw escape.
    is_raw: bool,
};

pub const Parser = struct {
    tokens: TokenList,
    tok: Index,
    allocator: std.mem.Allocator,
    err_msg: ?[]const u8,
    err_offset: ?u32 = null,
    err_end: ?u32 = null,
    diagnostics: ?*errors.DiagnosticList = null,
    /// Type param names from enclosing generic struct (set while parsing methods)
    struct_type_params: []const []const u8 = &.{},
    /// The name of the struct, union, enum or member whose body is being
    /// parsed — what `@This()` spells; null outside a type body.
    type_body_name: ?TypeBodyName = null,
    /// The statement header being parsed, with the `{` `(` `[` depth it was
    /// taken at: the header reserves exactly the group written at that depth,
    /// so `{` opens the statement body (`if x != .{1, 2} { … }`,
    /// `while cond { … }`, `match F(args) { case … }`, `push expr { … }`) and
    /// a SPACED `(` before `{` or `=>` ends a `for` header. A group opened
    /// after the header began holds its contents one deeper, where the
    /// reservation does not apply and `expr { … }` juxtaposes as usual.
    /// Saved and restored around each header expression, so a header nested in
    /// another gets its own.
    header: ?Header = null,
    /// True inside a juxtaposition's own brace group, where `,` ends an item
    /// the way `;` does. Cleared by every nested block.
    comma_separates_items: bool = false,
    in_defer_body: bool = false,
    /// The depth of the enclosing scope blocks of an `@`-rooted scope
    /// (`@comptime :: scope { fs :: scope { … } }`). There a member
    /// signature with no body is a compiler-owned function.
    in_at_scope: u32 = 0,
    /// Set for the statement just parsed: true when it is an EXPRESSION
    /// statement, whose value the enclosing block can hand on (`endExprStatement`);
    /// false for a declaration (`endDeclaration`). `parseBlock` reads it after the
    /// last statement to set `Block.produces_value`. Reset at the top of
    /// `parseStmt` so the forms that end through neither (return, break, `push`, …)
    /// leave it false. A `;` does not enter into it: the terminator separates
    /// statements and carries no value semantics.
    ///
    /// The mark belongs to ONE statement list at a time: every recursive
    /// statement container (`parseBlock`, `parseMatchBody`, the arrow body of
    /// `parseForExpr`) saves and restores it, so a nested body classifies its own
    /// statements and never the statement that encloses it. Without that, a
    /// nested tail expression would reclassify an enclosing declaration — the
    /// forms that end through `expectStatementEnd` rather than `endDeclaration`
    /// (`::` bindings, assignments, `return`, `defer`) have nothing else to
    /// clear it.
    last_stmt_produces_value: bool = false,
    /// True while parsing a parameter's default expression — the one place
    /// `@caller` may be written.
    in_param_default: bool = false,
    /// False while parsing the target type of `as` / `as?`: there a `/` after
    /// a `$T` binder is division, not a bound list (`x as $T / 2`).
    allow_type_bounds: bool = true,
    /// A `|` after a bound opens its next alternative; false where `|` closes
    /// a closure literal's parameter list.
    allow_bound_alternatives: bool = true,

    /// Lexes `source` and owns the resulting list from `allocator`.
    pub fn init(allocator: std.mem.Allocator, source: [:0]const u8) error{OutOfMemory}!Parser {
        return initFromTokens(allocator, try lexer.lex(allocator, source));
    }

    /// Borrows an already-built list.
    pub fn initFromTokens(allocator: std.mem.Allocator, tokens: TokenList) Parser {
        return .{
            .tokens = tokens,
            .tok = tokens.first(),
            .allocator = allocator,
            .err_msg = null,
            .err_offset = null,
        };
    }

    fn createNode(self: *Parser, start: u32, data: Node.Data) !*Node {
        const node = try self.allocator.create(Node);
        node.* = .{ .span = .{ .start = start, .end = self.tokens.end(self.tokens.prev(self.tok)) }, .data = data };
        return node;
    }

    pub fn atEof(self: *const Parser) bool {
        return self.tokens.tag(self.tok) == .eof;
    }

    pub fn parse(self: *Parser) anyerror!*Node {
        var decls = std.ArrayList(*Node).empty;
        while (self.tokens.tag(self.tok) != .eof) {
            const decl = try self.parseTopLevel();
            try decls.append(self.allocator, decl);
        }
        const node = try self.createNode(0, .{ .root = .{ .decls = try decls.toOwnedSlice(self.allocator) } });
        return node;
    }

    fn parseTopLevel(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);

        // `private NAME …` — a module-scope declaration restricted to its
        // declaring source file. Only identifier-headed declarations take the
        // modifier; every directive/block form is rejected with a placement
        // diagnostic.
        if (self.tokens.tag(self.tok) == .kw_private) {
            self.advance();
            switch (self.tokens.tag(self.tok)) {
                .at_import => return self.fail("'private' is not allowed on a flat '@import'; only a named import ('name :: @import \"…\"') can be private"),
                .kw_asm => return self.fail("'private' is not allowed on global 'asm'"),
                .at_run => return self.fail("'private' is not allowed on a standalone '@run'"),
                .at_framework => return self.fail("'private' is not allowed on '@framework'"),
                .kw_impl => return self.fail("'private' is not allowed on an 'impl' block"),
                .at_identifier => {
                    const at_name = self.tokens.slice(self.tok);
                    if (std.mem.eql(u8, at_name, "@error"))
                        return self.fail("'private' is not allowed on '@error'");
                    if (std.mem.eql(u8, at_name, contracts.test_head))
                        return self.fail("'private' is not allowed on '@test'");
                },
                .at_context_extend => return self.fail("'private' is not allowed on '@context.extend'"),
                .kw_inline => return self.fail("'private' is not allowed on 'inline if'; mark the declarations inside its branches instead"),
                .dot_dot => return self.fail("'private' is not allowed on a spread"),
                .kw_private => return self.fail("duplicate 'private'"),
                else => {},
            }
            if (!self.isIdentLike() and self.tokens.tag(self.tok) != .kw_Self) {
                return self.fail("expected a declaration name after 'private'");
            }
            const node = try self.parseTopLevelNamedDecl();
            if (node.data == .scope_decl) return self.failAt(node.span, "'private' is not allowed on a scope block");
            node.visibility = .private;
            return node;
        }

        if (self.tokens.tag(self.tok) == .dot_dot) return self.parseSpreadDecl();
        if (self.tokens.tag(self.tok) == .at_import) return self.parseFlatImport();

        // Top-level (module-scope) global assembly: `asm { "tmpl", };`
        // (template only — no operands/volatile/clobbers). The in-function
        // `asm { … }` expression form is parsed in `parsePrimary` instead.
        if (self.tokens.tag(self.tok) == .kw_asm) {
            return self.parseAsmGlobal(start);
        }

        // Top-level @run directive
        if (self.tokens.tag(self.tok) == .at_run) {
            self.advance();
            const expr = try self.parseExpr();
            try self.expectStatementEnd();
            return try self.createNode(start, .{ .comptime_expr = .{ .expr = expr } });
        }

        // Top-level @framework directive: link against an Apple framework.
        if (self.tokens.tag(self.tok) == .at_framework) {
            self.advance();
            if (self.tokens.tag(self.tok) != .string_literal) {
                return self.fail("expected string after '@framework'");
            }
            const raw = self.tokens.slice(self.tok);
            const fw_name = raw[1 .. raw.len - 1];
            self.advance();
            try self.expectStatementEnd();
            return try self.createNode(start, .{ .framework_decl = .{ .name = fw_name } });
        }

        // impl Protocol for Type { methods }
        if (self.tokens.tag(self.tok) == .kw_impl) {
            return self.parseImplBlock(start);
        }

        // Top-level `inline if` / `inline for` — compile-time expansion forms.
        // Both bodies hold module-scope declarations, spliced into module scope
        // by lowering's `expandModuleDrivers`.
        if (self.tokens.tag(self.tok) == .kw_inline) {
            if (self.peekNext() == .kw_if) {
                self.advance(); // skip 'inline'
                const expr = try self.parseIfExpr(.bit_or, .module);
                markComptimeIfChain(expr);
                return expr;
            }
            if (self.peekNext() == .kw_match) {
                self.advance(); // skip 'inline'
                const expr = try self.parseMatchExpr(.module);
                expr.data.match_expr.is_comptime = true;
                return expr;
            }
            if (self.peekNext() == .kw_for) {
                self.advance(); // skip 'inline'
                const expr = try self.parseForExpr(.module);
                expr.data.for_expr.is_inline = true;
                return expr;
            }
        }

        // Top-level `@error("msg");` — compile-time diagnostic.
        if (self.isErrorContractCall()) {
            return self.parseErrorDirective();
        }

        // Top-level `@test("name", ...) { body }` — test declaration.
        if (self.isTestDeclHead()) {
            return self.parseTestDecl();
        }

        // Top-level `@context.extend name: Type = default;` — declares a field
        // of the program's assembled Context.
        if (self.tokens.tag(self.tok) == .at_context_extend) return self.parseContextExtend(start);

        // All top-level declarations start with an identifier. An `@` name is
        // one too: the compiler-maintained contracts are ordinary stdlib
        // declarations, source-visible and reviewable. Which `@` names exist
        // and which module owns each is `contracts`' registry, checked after
        // parsing where the declaring file is known.
        if (!self.isIdentLike() and self.tokens.tag(self.tok) != .kw_Self and self.tokens.tag(self.tok) != .at_identifier) {
            return self.fail("expected identifier at top level");
        }
        return self.parseTopLevelNamedDecl();
    }

    fn parseFlatImport(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        try self.expect(.at_import);
        if (self.tokens.tag(self.tok) == .identifier and std.mem.eql(u8, self.tokens.slice(self.tok), "c") and self.peekNext() == .l_brace) {
            self.advance();
            return self.parseCImportBlock(start, null, false);
        }
        if (self.tokens.tag(self.tok) != .string_literal) {
            return self.fail("expected string path after '@import'");
        }
        const raw = self.tokens.slice(self.tok);
        const path = raw[1 .. raw.len - 1];
        self.advance();
        try self.expectStatementEnd();
        return self.createNode(start, .{ .import_decl = .{ .path = path, .name = null } });
    }

    fn parseSpreadDecl(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        try self.expect(.dot_dot);
        const source = if (self.tokens.tag(self.tok) == .at_import)
            try self.parseFlatImport()
        else blk: {
            if (!self.isIdentLike()) return self.fail("expected a scope path or '@import' after '..'");
            const path_start = self.tokens.start(self.tok);
            const name = self.tokens.slice(self.tok);
            const is_raw = self.tokens.flagsOf(self.tok).is_raw;
            self.advance();
            var path = try self.createNode(path_start, .{ .identifier = .{ .name = name, .is_raw = is_raw } });
            while (self.tokens.tag(self.tok) == .dot) {
                self.advance();
                const member = self.dotMember() orelse return self.fail("expected a name after '.' in a scope path");
                path = try self.createNode(path_start, .{ .field_access = .{ .object = path, .field = member.name, .field_is_raw = member.is_raw } });
            }
            try self.expectStatementEnd();
            break :blk path;
        };
        return self.createNode(start, .{ .spread_decl = .{ .source = source } });
    }

    fn parseScopeDecl(self: *Parser, name: []const u8, name_span: ast.Span, start: u32, is_raw: bool) anyerror!*Node {
        try self.expect(.kw_scope);
        try self.expect(.l_brace);
        const at_rooted = self.in_at_scope > 0 or contracts.isAtName(name);
        if (at_rooted) self.in_at_scope += 1;
        defer if (at_rooted) {
            self.in_at_scope -= 1;
        };
        var decls = std.ArrayList(*Node).empty;
        while (self.tokens.tag(self.tok) != .r_brace and !self.atEof()) {
            try decls.append(self.allocator, try self.parseTopLevel());
        }
        try self.expect(.r_brace);
        if (self.tokens.tag(self.tok) == .semicolon) self.advance();
        return self.createNode(start, .{ .scope_decl = .{
            .name = name,
            .name_span = name_span,
            .decls = try decls.toOwnedSlice(self.allocator),
            .is_raw = is_raw,
        } });
    }

    /// The identifier-headed module-scope declaration tail (`NAME :: …`,
    /// `NAME : T [:|=] …`, `NAME := …`). Shared by the plain and
    /// `private`-prefixed top-level paths; the caller has already verified an
    /// identifier-like token is current.
    fn parseTopLevelNamedDecl(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        const name = self.tokens.slice(self.tok);
        const name_span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
        const name_is_raw = self.tokens.flagsOf(self.tok).is_raw;
        self.advance();

        // IDENT :: ...
        if (self.tokens.tag(self.tok) == .colon_colon) {
            self.advance();
            return self.parseConstBinding(name, name_span, start, name_is_raw, .module);
        }

        // IDENT : type : value; (typed constant)
        // IDENT : type = value; (typed variable)
        if (self.tokens.tag(self.tok) == .colon) {
            self.advance();
            return self.parseTypedBinding(name, name_span, start, name_is_raw);
        }

        // IDENT := value; (variable)
        if (self.tokens.tag(self.tok) == .colon_equal) {
            self.advance();
            const value = try self.parseExpr();
            try self.endDeclaration(value);
            return try self.createNode(start, .{ .var_decl = .{ .name = name, .name_span = name_span, .type_annotation = null, .value = value, .is_raw = name_is_raw } });
        }

        return self.fail("expected '::', ':=', or ':' after identifier");
    }

    fn parseConstBinding(self: *Parser, name: []const u8, name_span: ast.Span, start_pos: u32, name_is_raw: bool, placement: Placement) anyerror!*Node {
        if (self.tokens.tag(self.tok) == .kw_scope) {
            if (placement != .module) return self.fail("a scope block is only allowed at file top level or inside another scope");
            return self.parseScopeDecl(name, name_span, start_pos, name_is_raw);
        }

        // After `::`
        // Could be: @run expr, enum { ... }, (params) -> type { body }, or expr;

        // Namespaced import: name :: @import "path"; or name :: @import c { ... };
        if (self.tokens.tag(self.tok) == .at_import) {
            self.advance();
            // Check for name :: @import c { ... }
            if (self.tokens.tag(self.tok) == .identifier and std.mem.eql(u8, self.tokens.slice(self.tok), "c") and self.peekNext() == .l_brace) {
                self.advance(); // consume 'c'
                return self.parseCImportBlock(start_pos, name, name_is_raw);
            }
            if (self.tokens.tag(self.tok) != .string_literal) {
                return self.fail("expected string path after '@import'");
            }
            const raw = self.tokens.slice(self.tok);
            const path = raw[1 .. raw.len - 1];
            self.advance();
            try self.expectStatementEnd();
            return try self.createNode(start_pos, .{ .import_decl = .{ .path = path, .name = name, .is_raw = name_is_raw } });
        }

        // Named library: name :: @library "libname";
        if (self.tokens.tag(self.tok) == .at_library) {
            self.advance();
            if (self.tokens.tag(self.tok) != .string_literal) {
                return self.fail("expected string after '@library'");
            }
            const raw = self.tokens.slice(self.tok);
            const lib_name = raw[1 .. raw.len - 1];
            self.advance();
            try self.expectStatementEnd();
            return try self.createNode(start_pos, .{ .library_decl = .{ .lib_name = lib_name, .name = name, .is_raw = name_is_raw } });
        }

        // Compile-time evaluation: name :: @run expr;
        if (self.tokens.tag(self.tok) == .at_run) {
            const run_start = self.tokens.start(self.tok);
            self.advance();
            const inner = try self.parseExpr();
            try self.expectStatementEnd();
            const ct = try self.createNode(run_start, .{ .comptime_expr = .{ .expr = inner } });
            return try self.createNode(start_pos, .{ .const_decl = .{ .name = name, .type_annotation = null, .value = ct, .name_span = name_span, .is_raw = name_is_raw } });
        }

        // Enum declaration
        if (self.tokens.tag(self.tok) == .kw_enum) {
            const node = try self.parseEnumDecl(name, start_pos, name_is_raw);
            if (self.tokens.tag(self.tok) == .semicolon) self.advance();
            return node;
        }

        // Error-set declaration: `name :: error { A; B: i32 }`. An inline set is
        // also a `|` operand, and there the declaration binds the composition.
        if (self.tokens.tag(self.tok) == .kw_error) {
            const members = try self.parseErrorSetBody();
            if (self.tokens.tag(self.tok) != .pipe) {
                const set = try self.errorSetNode(name, start_pos, name_is_raw, members);
                if (self.tokens.tag(self.tok) == .semicolon) self.advance();
                return set;
            }
            const head = try self.errorSetNode("__anon", start_pos, false, members);
            const composed = try self.parseBinaryRhs(head, Prec.none, .bit_or);
            try self.endDeclaration(composed);
            return try self.createNode(start_pos, .{ .const_decl = .{ .name = name, .type_annotation = null, .value = composed, .name_span = name_span, .is_raw = name_is_raw } });
        }

        // Struct declaration
        if (self.tokens.tag(self.tok) == .kw_struct) {
            const node = try self.parseStructDecl(name, start_pos, name_is_raw);
            if (self.tokens.tag(self.tok) == .semicolon) self.advance();
            return node;
        }

        // Constraint / interface declaration. Both head words are CONTEXTUAL:
        // ordinary identifiers everywhere but this slot, where an opening body
        // (after the optional parameter list) is what marks the head.
        if (self.protocolHeadKind()) |kind| {
            return self.parseProtocolDecl(name, start_pos, name_is_raw, kind);
        }

        // Open-set declaration heads. Both are `@` names with an argument list,
        // and both open a body, so they are declaration FORMS — neither a
        // stdlib-declared contract nor a compiler-formed type.
        if (self.tokens.tag(self.tok) == .at_identifier) {
            const at_name = self.tokens.slice(self.tok);
            if (std.mem.eql(u8, at_name, contracts.open_set_head)) {
                return self.parseOpenSetDecl(name, start_pos, name_is_raw);
            }
            if (std.mem.eql(u8, at_name, contracts.open_variant_head)) {
                return self.parseOpenVariantDecl(name, start_pos, name_is_raw);
            }
        }

        // Runtime-class binding: `Name :: @JniClass("path", extends = Super, implements = .[I], main = true) @extern() { … }`
        if (self.tokens.tag(self.tok) == .at_identifier) {
            if (self.runtimeKindForAtName(self.tokens.slice(self.tok))) |kind| {
                return self.parseRuntimeClassDecl(name, start_pos, kind, name_is_raw);
            }
        }

        // C-style union declaration
        if (self.tokens.tag(self.tok) == .kw_union) {
            const node = try self.parseUnionDecl(name, start_pos, name_is_raw);
            if (self.tokens.tag(self.tok) == .semicolon) self.advance();
            return node;
        }

        // UFCS forms:
        //   name :: ufcs (params) -> ret { body }   — fn declared dot-callable
        //   name :: ufcs target;                    — dot-callable alias
        if (self.tokens.tag(self.tok) == .kw_ufcs) {
            self.advance();
            if (self.tokens.tag(self.tok) == .l_paren) {
                const node = try self.parseFnDecl(name, name_span, name_is_raw, start_pos);
                node.data.fn_decl.is_ufcs = true;
                return node;
            }
            if (self.tokens.tag(self.tok) != .identifier) {
                return self.fail("expected '(' (a ufcs function declaration) or a function name (a ufcs alias) after 'ufcs'");
            }
            const target = self.tokens.slice(self.tok);
            self.advance();
            try self.expectStatementEnd();
            return try self.createNode(start_pos, .{ .ufcs_alias = .{ .name = name, .target = target, .is_raw = name_is_raw } });
        }

        // A compiler-owned function: `@NAME :: (params) [-> R];`. The sigil is
        // the whole marker, so the signature stands alone with no body. It routes
        // ahead of the function-definition heuristic, which reads a bodyless
        // `(types) -> R` as a function-type alias.
        if (name.len > 0 and name[0] == '@' and self.tokens.tag(self.tok) == .l_paren) {
            return self.parseAtFnDecl(name, name_span, start_pos, name_is_raw);
        }
        // A member of an `@`-rooted scope is a compiler-owned function too: the
        // sigil of the scope covers its members.
        if (placement == .module and self.in_at_scope > 0 and self.tokens.tag(self.tok) == .l_paren) {
            return self.parseAtFnDecl(name, name_span, start_pos, name_is_raw);
        }

        // Function declaration: (params) -> type { body } or () { body }
        if (self.tokens.tag(self.tok) == .l_paren) {
            // Look ahead: is this a function or an expression starting with `(`?
            // Heuristic: if after matching parens we see `{` or `->`, it's a function.
            if (self.isFunctionDef()) {
                return self.parseFnDecl(name, name_span, name_is_raw, start_pos);
            }
        }

        // Bare block shorthand: name :: { body } is equivalent to name :: () { body }
        if (self.tokens.tag(self.tok) == .l_brace) {
            const body = try self.parseBlock();
            return try self.createNode(start_pos, .{ .fn_decl = .{ .name = name, .params = &.{}, .return_type = null, .body = body, .name_span = name_span, .is_raw = name_is_raw } });
        }

        // A type-constructor head after `::` opens a type ALIAS
        // (`CB :: Closure(i32) -> i32;`), so the RHS parses with the type
        // grammar; anything else is a constant expression.
        const value = if (self.atTypeConstructorHead())
            try self.parseTypeExpr()
        else
            try self.parseExpr();

        try self.expectStatementEnd();
        return try self.createNode(start_pos, .{ .const_decl = .{ .name = name, .type_annotation = null, .value = value, .name_span = name_span, .is_raw = name_is_raw } });
    }

    fn parseCImportBlock(self: *Parser, start: u32, name: ?[]const u8, name_is_raw: bool) anyerror!*Node {
        try self.expect(.l_brace);
        var includes = std.ArrayList([]const u8).empty;
        var sources = std.ArrayList([]const u8).empty;
        var defines = std.ArrayList([]const u8).empty;
        var flags = std.ArrayList([]const u8).empty;

        while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
            if (self.tokens.tag(self.tok) == .at_include) {
                self.advance();
                if (self.tokens.tag(self.tok) != .string_literal) return self.fail("expected string after '@include'");
                const raw = self.tokens.slice(self.tok);
                try includes.append(self.allocator, raw[1 .. raw.len - 1]);
                self.advance();
                try self.expect(.semicolon);
            } else if (self.tokens.tag(self.tok) == .at_source) {
                self.advance();
                if (self.tokens.tag(self.tok) != .string_literal) return self.fail("expected string after '@source'");
                const raw = self.tokens.slice(self.tok);
                try sources.append(self.allocator, raw[1 .. raw.len - 1]);
                self.advance();
                try self.expect(.semicolon);
            } else if (self.tokens.tag(self.tok) == .at_define) {
                self.advance();
                if (self.tokens.tag(self.tok) != .string_literal) return self.fail("expected string after '@define'");
                const raw = self.tokens.slice(self.tok);
                try defines.append(self.allocator, raw[1 .. raw.len - 1]);
                self.advance();
                try self.expect(.semicolon);
            } else if (self.tokens.tag(self.tok) == .at_flags) {
                self.advance();
                if (self.tokens.tag(self.tok) != .string_literal) return self.fail("expected string after '@flags'");
                const raw = self.tokens.slice(self.tok);
                try flags.append(self.allocator, raw[1 .. raw.len - 1]);
                self.advance();
                try self.expect(.semicolon);
            } else {
                return self.fail("unexpected token inside '@import c { ... }'");
            }
        }
        try self.expect(.r_brace);
        try self.expectStatementEnd();

        return try self.createNode(start, .{ .c_import_decl = .{
            .includes = try includes.toOwnedSlice(self.allocator),
            .sources = try sources.toOwnedSlice(self.allocator),
            .defines = try defines.toOwnedSlice(self.allocator),
            .flags = try flags.toOwnedSlice(self.allocator),
            .name = name,
            .is_raw = name_is_raw,
        } });
    }

    fn parseTypedBinding(self: *Parser, name: []const u8, name_span: ast.Span, start_pos: u32, name_is_raw: bool) anyerror!*Node {
        // After `name :`
        // Parse type
        const type_node = try self.parseTypeExpr();
        const attrs = try self.parseBindingAttributes();
        const linkage: Linkage = attrs.linkage orelse .{ .modifier = .none };
        const is_extern = linkage.modifier == .extern_;
        const is_export = linkage.modifier == .export_;

        if (is_extern) {
            // name : type @extern(LIB, "csym");   (extern data global, resolved
            // at link time)
            if (attrs.storage.section != null or attrs.storage.alignment != null) {
                const at = if (attrs.storage.alignment) |alignment| alignment.span else attrs.storage.section_span;
                return self.failAt(at, "'@align' and '@section' place storage: an '@extern' binding has none");
            }
            if (!self.atStatementEnd())
                return self.fail("an '@extern' binding has no value: end it with ';'");
            try self.expectStatementEnd();
            return try self.createNode(start_pos, .{ .var_decl = .{
                .name = name,
                .name_span = name_span,
                .type_annotation = type_node,
                .value = null,
                .is_extern = true,
                .extern_lib = linkage.lib,
                .extern_name = linkage.name,
                .is_raw = name_is_raw,
                .storage = attrs.storage,
                .linkage_span = attrs.linkage_span,
            } });
        }

        if (self.atStatementEnd()) {
            // name : type; is name : type = @default;
            const value = try self.allocator.create(Node);
            value.* = .{ .span = type_node.span, .data = .{ .default_value = {} } };
            try self.expectStatementEnd();
            return try self.createNode(start_pos, .{ .var_decl = .{
                .name = name,
                .name_span = name_span,
                .type_annotation = type_node,
                .value = value,
                .is_raw = name_is_raw,
                .storage = attrs.storage,
                .is_export = is_export,
                .export_name = linkage.name,
                .linkage_span = attrs.linkage_span,
            } });
        }

        if (self.tokens.tag(self.tok) == .colon) {
            // name : type : value; (typed constant)
            self.advance();
            const value = try self.parseExpr();
            try self.endDeclaration(value);
            return try self.createNode(start_pos, .{ .const_decl = .{
                .name = name,
                .type_annotation = type_node,
                .value = value,
                .name_span = name_span,
                .is_raw = name_is_raw,
                .storage = attrs.storage,
                .is_export = is_export,
                .export_name = linkage.name,
            } });
        }

        if (self.tokens.tag(self.tok) == .equal) {
            // name : type = value; (typed variable)
            self.advance();
            const value = try self.parseExpr();
            try self.endDeclaration(value);
            return try self.createNode(start_pos, .{ .var_decl = .{
                .name = name,
                .name_span = name_span,
                .type_annotation = type_node,
                .value = value,
                .is_raw = name_is_raw,
                .storage = attrs.storage,
                .is_export = is_export,
                .export_name = linkage.name,
                .linkage_span = attrs.linkage_span,
            } });
        }

        return self.fail("expected ':', '=', ';', '@align(…)', '@section(…)', '@export(…)' or '@extern(…)' after type annotation");
    }

    const BindingAttributes = struct {
        storage: ast.StorageAttrs = .{},
        linkage: ?Linkage = null,
        linkage_span: ast.Span = .{ .start = 0, .end = 0 },
    };

    /// The `@align(N)`, `@section("…")` and `@export(…)` or `@extern(…)`
    /// attributes after a binding's type, in any order, each at most once.
    fn parseBindingAttributes(self: *Parser) anyerror!BindingAttributes {
        var out: BindingAttributes = .{};
        while (true) {
            const ann_start = self.tokens.start(self.tok);
            switch (self.tokens.tag(self.tok)) {
                .at_align, .at_section => try self.parseStorageAttr(&out.storage, "a binding"),
                .at_extern, .at_export => {
                    if (out.linkage) |prior| {
                        const is_extern = self.tokens.tag(self.tok) == .at_extern;
                        if (is_extern != (prior.modifier == .extern_))
                            return self.fail("conflicting linkage: '@extern' and '@export' cannot be combined — a declaration is either an import ('@extern') or a definition ('@export')");
                        return self.fail(if (is_extern) "a binding takes one '@extern(…)'" else "a binding takes one '@export(…)'");
                    }
                    out.linkage = try self.parseLinkage(.lib_and_symbol);
                    out.linkage_span = .{ .start = ann_start, .end = self.tokens.end(self.tokens.prev(self.tok)) };
                },
                else => return out,
            }
        }
    }

    /// One `@align(N)` or `@section("…")`, the attribute token current, into
    /// `storage`. `owner` names the declaration kind in the diagnostics.
    fn parseStorageAttr(self: *Parser, storage: *ast.StorageAttrs, comptime owner: []const u8) anyerror!void {
        const ann_start = self.tokens.start(self.tok);
        if (self.tokens.tag(self.tok) == .at_align) {
            if (storage.alignment != null) return self.fail(owner ++ " takes one '@align(…)'");
            self.advance();
            try self.expect(.l_paren);
            storage.alignment = try self.parseExpr();
            try self.expect(.r_paren);
            return;
        }
        if (storage.section != null) return self.fail(owner ++ " takes one '@section(…)'");
        self.advance();
        try self.expect(.l_paren);
        if (self.tokens.tag(self.tok) != .string_literal)
            return self.fail("'@section' takes the section name as a string literal: '@section(\".text.boot\")'");
        const raw = self.tokens.slice(self.tok);
        const section = raw[1 .. raw.len - 1];
        if (section.len == 0) return self.fail("'@section' takes a section name that is not empty");
        self.advance();
        try self.expect(.r_paren);
        storage.section = section;
        storage.section_span = .{ .start = ann_start, .end = self.tokens.end(self.tokens.prev(self.tok)) };
    }

    /// Parse a function/method/lambda/closure/fn-pointer return type.
    ///
    /// The canonical failable / multi-return spelling wraps the result list in
    /// parens: `-> (T, !)`, `-> (A, B, !)`, `-> (x: A, y: B, !)` — the error
    /// channel is the last slot. A bare `-> !` (error-only, no value) is parsed
    /// by `parseTypeExpr` as an `error_type_expr` and is unaffected.
    ///
    /// A trailing `!` after the value type (`-> T !`) is
    /// REJECTED; the error channel is only ever a slot in the parens.
    fn parseFnReturnType(self: *Parser) anyerror!*Node {
        const ty = try self.parseTypeExpr();

        // A trailing `!` after a VALUE return type is rejected.
        // (`-> !` already parsed to an error_type_expr above, so a
        // `!` after one would be a doubled channel — leave that to the normal
        // "unexpected token" path.)
        if (self.tokens.tag(self.tok) == .bang and ty.data != .error_type_expr) {
            return self.fail("a failable return is written `(T, !)` — or `(A, B, !)` for multiple values — not `T !`");
        }
        return ty;
    }

    /// The RHS of `is` — a TYPE, never a value expression. `struct` / `enum` /
    /// `union` are reserved words, so the category slot spells them here; every
    /// other target (including the lowercase category words) is the ordinary
    /// type grammar.
    fn parseIsTarget(self: *Parser) anyerror!*Node {
        switch (self.tokens.tag(self.tok)) {
            .kw_struct, .kw_enum, .kw_union => {
                const start = self.tokens.start(self.tok);
                const word = self.tokens.slice(self.tok);
                self.advance();
                return try self.createNode(start, .{ .type_expr = .{ .name = word } });
            },
            else => return self.parseTypeExpr(),
        }
    }

    /// The `:X` of a terminated `[N:X]T` / `[:X]T` / `[*:X]T`, positioned on the
    /// `:` and leaving the cursor on the `]`.
    fn parseTypeSentinel(self: *Parser) anyerror!i64 {
        self.advance(); // skip ':'
        if (self.tokens.tag(self.tok) != .int_literal) {
            return self.fail("expected sentinel value after ':'");
        }
        const text = self.tokens.slice(self.tok);
        const raw = self.parseIntLiteralText(text) orelse return self.fail("invalid sentinel value");
        const value = std.math.cast(i64, raw) orelse return self.fail("sentinel value out of range");
        self.advance();
        return value;
    }

    fn parseTypeExpr(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        // A compiler-formed contract (`@Init`, `@BuildBlock`) is a CONSTRAINT: it
        // names a bound, never a type, and `parseCompilerFormedType` says so.
        // Every other `@` name in type position names a compiler-maintained
        // stdlib declaration (`@SourceSite`) and resolves like any other type.
        if (self.tokens.tag(self.tok) == .at_identifier) {
            const at_name = self.tokens.slice(self.tok);
            // `@Slice(T, Len)` is the type constructor; nullary `@Slice` is
            // the declared ABI view. Other formed names always take arguments.
            if (contracts.isTypeConstructor(at_name) and self.peekTag(1) == .l_paren) {
                return self.parseCompilerFormedType(start);
            }
            if (isCompilerFormedTypeName(at_name)) {
                return self.parseCompilerFormedType(start);
            }
            if (std.mem.eql(u8, at_name, "@typeInfo") and self.peekTag(1) == .l_paren) {
                return self.parseTypeInfoProjection(start);
            }
            // A type-returning builtin (`@pointeeType(P)`, `@typeOf(x)`) is a
            // parameterized head in a type slot, like a type-returning function.
            if ((std.mem.eql(u8, at_name, "@pointeeType") or std.mem.eql(u8, at_name, "@typeOf")) and self.peekTag(1) == .l_paren) {
                self.advance();
                return try self.createNode(start, .{ .parameterized_type_expr = .{
                    .name = at_name,
                    .args = try self.parseTypeArgList(),
                } });
            }
            // `@This()` is the enclosing type's own name: a generic body's
            // template name resolves to the instantiation being compiled.
            if (std.mem.eql(u8, at_name, "@This") and self.peekTag(1) == .l_paren) {
                const at_this = self.tok;
                self.advance();
                self.advance();
                try self.expect(.r_paren);
                const owner = self.type_body_name orelse
                    return self.failAt(self.tokens.token(at_this).loc, "'@This()' names the enclosing type; there is none here");
                return try self.createNode(start, .{ .type_expr = .{ .name = owner.name, .is_this = true, .is_raw = owner.is_raw } });
            }
            const at_idx = self.tok;
            self.advance();
            // A type-argument list is what a compiler-formed type takes; a
            // declared contract is a plain type name.
            if (self.tokens.tag(self.tok) == .l_paren) {
                return self.failAt(self.tokens.token(at_idx).loc, try self.unknownCompilerFormedTypeMsg(at_name));
            }
            return try self.createNode(start, .{ .type_expr = .{ .name = at_name } });
        }

        // Error channel type: `!` and the channel it takes. Legal only as the
        // trailing element of a multi-return result list (enforced by the
        // parenthesized-list loop below) or as a bare failable return type.
        // Sema restricts it to return positions.
        if (self.tokens.tag(self.tok) == .bang) {
            self.advance(); // skip '!'
            if (self.tokens.tag(self.tok) == .dollar) {
                self.advance(); // skip '$'
                if (self.tokens.tag(self.tok) != .identifier) return self.fail("expected a binder name after '!$'");
                const one = try self.allocator.alloc([]const u8, 1);
                one[0] = self.tokens.slice(self.tok);
                self.advance();
                return try self.createNode(start, .{ .error_type_expr = .{ .operands = one, .binder = true } });
            }
            // The empty set is the one inline set a channel takes.
            if (self.tokens.tag(self.tok) == .kw_error) {
                self.advance(); // skip 'error'
                try self.expect(.l_brace);
                if (self.tokens.tag(self.tok) != .r_brace) {
                    return self.fail("a channel takes no inline set with members — declare the set and write `!Set`");
                }
                self.advance(); // skip '}'
                return try self.createNode(start, .{ .error_type_expr = .{ .empty_set = true } });
            }
            return try self.createNode(start, .{ .error_type_expr = .{ .operands = try self.parseChannel() } });
        }

        // Optional type: ?T
        if (self.tokens.tag(self.tok) == .question) {
            self.advance(); // skip '?'
            const inner_type = try self.parseTypeExpr();
            return try self.createNode(start, .{ .optional_type_expr = .{ .inner_type = inner_type } });
        }

        // Pointer type: *T
        if (self.tokens.tag(self.tok) == .star) {
            self.advance(); // skip '*'
            const pointee_type = try self.parseTypeExpr();
            return try self.createNode(start, .{ .pointer_type_expr = .{ .pointee_type = pointee_type } });
        }

        // `[N]T`, `[_]T`, `[]T`, `[*]T` and each one's `:X`-terminated form.
        if (self.tokens.tag(self.tok) == .l_bracket) {
            self.advance(); // skip '['
            if (self.tokens.tag(self.tok) == .colon) {
                const sentinel = try self.parseTypeSentinel();
                try self.expect(.r_bracket);
                const elem_type = try self.parseTypeExpr();
                return try self.createNode(start, .{ .slice_type_expr = .{ .element_type = elem_type, .sentinel = sentinel } });
            }
            if (self.tokens.tag(self.tok) == .r_bracket) {
                self.advance(); // skip ']'
                const elem_type = try self.parseTypeExpr();
                return try self.createNode(start, .{ .slice_type_expr = .{ .element_type = elem_type } });
            }
            if (self.tokens.tag(self.tok) == .star) {
                self.advance(); // skip '*'
                const sentinel = if (self.tokens.tag(self.tok) == .colon) try self.parseTypeSentinel() else null;
                try self.expect(.r_bracket);
                const elem_type = try self.parseTypeExpr();
                return try self.createNode(start, .{ .many_pointer_type_expr = .{ .element_type = elem_type, .sentinel = sentinel } });
            }
            if (self.tokens.tag(self.tok) == .identifier and
                !self.tokens.flagsOf(self.tok).is_raw and
                std.mem.eql(u8, self.tokens.slice(self.tok), "_") and
                (self.peekNext() == .r_bracket or self.peekNext() == .colon))
            {
                self.advance(); // skip '_'
                const sentinel = if (self.tokens.tag(self.tok) == .colon) try self.parseTypeSentinel() else null;
                try self.expect(.r_bracket);
                const elem_type = try self.parseTypeExpr();
                return try self.createNode(start, .{ .array_type_expr = .{ .length = null, .element_type = elem_type, .sentinel = sentinel } });
            }
            const len_node = try self.parseExpr();
            const sentinel = if (self.tokens.tag(self.tok) == .colon) try self.parseTypeSentinel() else null;
            try self.expect(.r_bracket);
            const elem_type = try self.parseTypeExpr();
            return try self.createNode(start, .{ .array_type_expr = .{ .length = len_node, .element_type = elem_type, .sentinel = sentinel } });
        }

        // Generic type parameter introduction: $T or $T/Protocol1/Protocol2.
        // Also: pack-index type access $args[<int_literal>] — resolves to
        // the i-th element type of the active pack binding.
        if (self.tokens.tag(self.tok) == .dollar) {
            self.advance();
            if (self.tokens.tag(self.tok) != .identifier) {
                return self.fail("expected type parameter name after '$'");
            }
            const name = self.tokens.slice(self.tok);
            self.advance();
            // Pack-index access: $<pack_name>[<int_literal>]
            if (self.tokens.tag(self.tok) == .l_bracket) {
                self.advance(); // skip '['
                if (self.tokens.tag(self.tok) != .int_literal) {
                    return self.fail("expected integer literal in pack index");
                }
                const idx_text = self.tokens.slice(self.tok);
                // Strip `_` separators / honor `0x`/`0o`/`0b` prefixes via the
                // shared literal parser (matches every other int-literal site).
                const idx_u64 = self.parseIntLiteralText(idx_text) orelse {
                    return self.fail("invalid integer literal in pack index");
                };
                const idx_val = std.math.cast(u32, idx_u64) orelse {
                    return self.fail("pack index out of range");
                };
                self.advance();
                try self.expect(.r_bracket);
                return try self.createNode(start, .{ .pack_index_type_expr = .{
                    .pack_name = name,
                    .index = idx_val,
                } });
            }
            const pc: []const *Node = if (self.allow_type_bounds) try self.parseBoundList() else &.{};
            return try self.createNode(start, .{ .type_expr = .{ .name = name, .is_generic = true, .binder = .sigil, .protocol_constraints = pc } });
        }
        // Function type: (ParamTypes) -> ReturnType
        // Parenthesized type list: (T, !) failable / grouping
        // Named params (documentation only): (name: Type, ...) -> ReturnType
        if (self.tokens.tag(self.tok) == .l_paren) {
            // The `...` tail belongs to a function TYPE. Without a `->` these
            // parens are a grouping, the void type, or a result list, none of
            // which takes a tail.
            const is_fn_type = self.tagAfterParenGroup() == .arrow;
            self.advance(); // skip '('
            var param_types = std.ArrayList(*Node).empty;
            var param_names = std.ArrayList(?[]const u8).empty;
            // Per-element default value (`(sum: i32 = 0, …)`), 1:1 with
            // `param_types`; meaningful only for a multi-return signature
            // (`return_type_expr`) — ignored for grouping / function / tuple forms.
            var param_defaults = std.ArrayList(?*Node).empty;
            var any_default = false;
            var has_names = false;
            // An error channel type (`!` / `!Named`) is only valid as the
            // trailing element of a result list. Reject any element after it.
            var saw_error_type = false;
            // Track an explicit trailing comma so a single-element `(T,)` stays a
            // 1-tuple while `(T)` (no comma) is a GROUPING — see the grouping
            // return below.
            var had_trailing_comma = false;
            var is_c_variadic = false;
            // Span of the `...`, for the refusals that name it.
            var tail_span: ast.Span = .{ .start = 0, .end = 0 };
            while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
                if (param_types.items.len > 0) {
                    try self.expect(.comma);
                    if (self.tokens.tag(self.tok) == .r_paren) {
                        had_trailing_comma = true;
                        break; // trailing comma ok
                    }
                }
                if (saw_error_type) {
                    return self.fail("error type '!' must be the last element of a result list");
                }
                // The C-variadic tail is the last entry, so an ordinary
                // trailing comma may follow it and nothing else may.
                if (self.tokens.tag(self.tok) == .dot_dot_dot and is_fn_type) {
                    const dots = self.tokens.token(self.tok).loc;
                    is_c_variadic = true;
                    tail_span = .{ .start = dots.start, .end = dots.end };
                    self.advance();
                    if (self.tokens.tag(self.tok) == .comma) self.advance();
                    if (self.tokens.tag(self.tok) != .r_paren) {
                        return self.failAt(tail_span, "a C-variadic '...' tail must be the last parameter entry");
                    }
                    break;
                }
                // Pack expansion in a tuple/function type: `(..F(Ts))` /
                // `(..F(Ts.Arg))` / `(..Ts)`. Reuses `spread_expr`; its operand
                // is the per-element type expression (e.g. `F(Ts)`), carrying any
                // projection in `Ts.Arg` form.
                if (self.tokens.tag(self.tok) == .dot_dot) {
                    const spread_start = self.tokens.start(self.tok);
                    self.advance(); // skip '..'
                    const operand = try self.parseTypeExpr();
                    const spread = try self.createNode(spread_start, .{ .spread_expr = .{ .operand = operand } });
                    try param_names.append(self.allocator, null);
                    try param_types.append(self.allocator, spread);
                    try param_defaults.append(self.allocator, null);
                    continue;
                }
                // Check for optional param name: `name: Type`
                // An identifier followed by `:` (not `::` or `:=`) is a param name
                if (self.isIdentLike() and self.peekNext() == .colon) {
                    const pname = self.tokens.slice(self.tok);
                    self.advance(); // skip name
                    self.advance(); // skip ':'
                    try param_names.append(self.allocator, pname);
                    has_names = true;
                } else {
                    try param_names.append(self.allocator, null);
                }
                const elem = try self.parseTypeExpr();
                if (elem.data == .error_type_expr) saw_error_type = true;
                try param_types.append(self.allocator, elem);
                // Optional default value `name: Type = <expr>` — a multi-return
                // slot default. Parse it for every element (1:1 with types) and
                // attach only to a `return_type_expr` below.
                var elem_default: ?*Node = null;
                if (self.tokens.tag(self.tok) == .equal) {
                    self.advance(); // skip '='
                    elem_default = try self.parseExpr();
                    any_default = true;
                }
                try param_defaults.append(self.allocator, elem_default);
            }
            try self.expect(.r_paren);
            if (self.tokens.tag(self.tok) == .arrow) {
                // '->' present: function type. A failable return is the canonical
                // parenthesized list `(i64) -> (i64, !E)` (parseFnReturnType
                // rejects the bare `-> i64 !E` spelling).
                self.advance(); // skip '->'
                const return_type = try self.parseFnReturnType();
                const abi = try self.parseOptionalAbi();
                // A type has no linkage slot, so `@abi(.c)` is the only spelling
                // that gives the tail its C signature.
                if (is_c_variadic) {
                    if (abi == .naked or abi == .win64) {
                        return self.failAt(tail_span, if (abi == .naked)
                            "a C-variadic '...' tail cannot use explicit ABI '.naked'; use '@abi(.c)'"
                        else
                            "a C-variadic '...' tail cannot use explicit ABI '.win64'; use '@abi(.c)'");
                    }
                    if (abi != .c) {
                        return self.failAt(tail_span, "a C-variadic '...' tail requires '@abi(.c)'");
                    }
                }
                return try self.createNode(start, .{ .function_type_expr = .{
                    .param_types = try param_types.toOwnedSlice(self.allocator),
                    .param_names = if (has_names) try param_names.toOwnedSlice(self.allocator) else null,
                    .return_type = return_type,
                    .abi = abi,
                    .is_c_variadic = is_c_variadic,
                } });
            }
            // Empty parens `()` with no `->` is the void/unit type:
            // `a :: () -> () { }` is equivalent to `-> void`. (`() -> R` is the
            // zero-param function type, handled by the arrow branch above.)
            if (param_types.items.len == 0) {
                return try self.createNode(start, .{ .type_expr = .{ .name = "void" } });
            }
            // No '->': bare `(...)` in type position is GROUPING ONLY. A single
            // UNNAMED, non-spread element with NO trailing comma resolves to the
            // inner type. This lets `(Closure(i64,i64) -> i64)`, `?(?i64)`, etc.
            // parenthesize a type for readability.
            if (param_types.items.len == 1 and !had_trailing_comma and !has_names and
                param_types.items[0].data != .spread_expr)
            {
                return param_types.items[0];
            }
            // A bare-paren result list classifies by VALUE-slot count (fields
            // minus a trailing error channel — the error is ALWAYS the last slot):
            //   - ≥2 value slots → a MULTI-RETURN signature `(A, B)` /
            //     `(x: A, y: B)` / `(A, B, !)`: its OWN node (`return_type_expr`),
            //     a DISTINCT thing from a positional product value (return-only).
            //   - 1 value slot + error `(T, !)` → a SINGLE-value failable, exactly
            //     the failable `tuple_type_expr`.
            //   - anything else (a `(T,)` 1-product, a stray spread) → rejected;
            //     a product VALUE is `.{ … }` or a named struct.
            const last_is_err = param_types.items.len > 0 and
                param_types.items[param_types.items.len - 1].data == .error_type_expr;
            const value_count = param_types.items.len - @as(usize, if (last_is_err) 1 else 0);
            if (value_count >= 2 or (last_is_err and value_count == 1)) {
                var fnames: ?[]const []const u8 = null;
                if (has_names) {
                    // field_names is non-optional and must stay 1:1 with
                    // field_types; map an unnamed value slot to "" and a trailing
                    // error slot to the "!" placeholder (identified by position,
                    // never by this name — see errorChannelOf).
                    const nm = try self.allocator.alloc([]const u8, param_names.items.len);
                    for (param_names.items, 0..) |pn, i| {
                        nm[i] = pn orelse (if (last_is_err and i == param_names.items.len - 1) "!" else "");
                    }
                    fnames = nm;
                }
                const field_types = try param_types.toOwnedSlice(self.allocator);
                // ≥2 value slots → multi-return signature; a lone `(T, !)` is just
                // a single-value failable (= `-> T !`), a plain failable tuple.
                if (value_count >= 2) {
                    return try self.createNode(start, .{ .return_type_expr = .{
                        .field_types = field_types,
                        .field_names = fnames,
                        .field_defaults = if (any_default) try param_defaults.toOwnedSlice(self.allocator) else null,
                    } });
                }
                return try self.createNode(start, .{ .tuple_type_expr = .{
                    .field_types = field_types,
                    .field_names = fnames,
                } });
            }
            // Anything else (a `(T,)` 1-product, a spread): a product VALUE
            // is `.{ … }` or a named struct.
            return self.fail("a product value type is a named struct or `struct { ..P(Ts) }`; bare `(A, B)` is only a multi-return signature");
        }

        if (self.tokens.tag(self.tok).isTypeKeyword() or self.isIdentLike()) {
            // A backtick raw identifier (`` `i32 ``) in type position is the
            // LITERAL name `i32` used as a type reference — never the builtin /
            // reserved keyword, the conformer `Self` or the `Closure` type
            // constructor. The raw flag of each part rides onto the final
            // `type_expr` / `parameterized_type_expr` (`` `i32(i64) ``,
            // `` m.`i32 ``, `` `export.Kind ``), so resolution skips the
            // builtin classifier for a raw leaf and looks up a
            // `` `i32 ``-declared type.
            const name_tok = self.tok;
            const qualified = try self.parseQualifiedName();
            const name = qualified.name;
            const is_raw = qualified.is_raw;

            // Only a `Closure` IMMEDIATELY followed by `(` builds the type; a
            // bare one is an ordinary name.
            if (!is_raw and std.mem.eql(u8, name, "Closure") and self.tokens.tag(self.tok) == .l_paren) {
                return self.parseClosureTypeBody(start);
            }

            // Parameterized head: a generic struct, a parameterized protocol,
            // or a type-returning function.
            if (self.tokens.tag(self.tok) == .l_paren) {
                return try self.createNode(start, .{ .parameterized_type_expr = .{
                    .name = name,
                    .args = try self.parseTypeArgList(),
                    .is_raw = is_raw,
                    .qualifier_is_raw = qualified.qualifier_is_raw,
                } });
            }

            // Mark as generic if name matches an enclosing struct's type param
            var is_struct_generic = false;
            for (self.struct_type_params) |tp| {
                if (std.mem.eql(u8, tp, name)) {
                    is_struct_generic = true;
                    break;
                }
            }
            if (!is_raw and std.mem.eql(u8, name, "Self") and self.type_body_name != null) {
                return self.failAt(self.tokens.token(name_tok).loc, "'Self' is the conformer in a constraint or interface; a type names itself '@This()'");
            }
            return try self.createNode(start, .{ .type_expr = .{ .name = name, .is_generic = is_struct_generic, .is_raw = is_raw, .qualifier_is_raw = qualified.qualifier_is_raw } });
        }
        // Inline struct type in type position: struct { ... }
        if (self.tokens.tag(self.tok) == .kw_struct) {
            return try self.parseStructDecl("__anon", start, false);
        }
        // Inline C-style union in type position: union { ... }
        if (self.tokens.tag(self.tok) == .kw_union) {
            return try self.parseUnionDecl("__anon", start, false);
        }
        // Inline enum type in type position: enum { ... }
        if (self.tokens.tag(self.tok) == .kw_enum) {
            return try self.parseEnumDecl("__anon", start, false);
        }
        return self.fail("expected type name");
    }

    /// `IDENT ('.' IDENT)*` — a dotted path in type position, joined into one
    /// name. A `.` that no name follows stays for the caller.
    fn parseQualifiedName(self: *Parser) anyerror!QualifiedName {
        var name = self.tokens.slice(self.tok);
        var is_raw = self.tokens.flagsOf(self.tok).is_raw;
        var qualifier_is_raw = std.ArrayList(bool).empty;
        self.advance();
        while (self.tokens.tag(self.tok) == .dot) {
            const dot_saved = self.tok;
            self.advance();
            if (self.tokens.tag(self.tok) == .identifier or self.tokens.tag(self.tok).isKeyword()) {
                name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ name, self.tokens.slice(self.tok) });
                try qualifier_is_raw.append(self.allocator, is_raw);
                is_raw = self.tokens.flagsOf(self.tok).is_raw;
                self.advance();
            } else {
                self.tok = dot_saved;
                break;
            }
        }
        return .{ .name = name, .is_raw = is_raw, .qualifier_is_raw = try qualifier_is_raw.toOwnedSlice(self.allocator) };
    }

    /// `chan = set_ref | '(' set_ref ('|' set_ref)+ ')'` — what a `!` takes, as
    /// the list of set references it names. Empty when the `!` stands bare.
    fn parseChannel(self: *Parser) anyerror![]const []const u8 {
        if (self.tokens.tag(self.tok) == .l_paren) {
            self.advance(); // skip '('
            var operands = std.ArrayList([]const u8).empty;
            while (true) {
                if (self.tokens.tag(self.tok) != .identifier) return self.fail("expected an error set name in the channel");
                try operands.append(self.allocator, (try self.parseQualifiedName()).name);
                if (self.tokens.tag(self.tok) != .pipe) break;
                self.advance(); // skip '|'
            }
            try self.expect(.r_paren);
            if (operands.items.len < 2) {
                return self.fail("a parenthesized channel composes two or more sets — one set is written `!Set`");
            }
            return try operands.toOwnedSlice(self.allocator);
        }
        if (self.tokens.tag(self.tok) != .identifier) return &.{};
        const one = try self.allocator.alloc([]const u8, 1);
        one[0] = (try self.parseQualifiedName()).name;
        return one;
    }

    /// The bounds trailing a type-variable binder: `('/' BoundExpr)*`.
    fn parseBoundList(self: *Parser) anyerror![]const *Node {
        var bounds = std.ArrayList(*Node).empty;
        while (self.tokens.tag(self.tok) == .slash) {
            self.advance(); // skip '/'
            try bounds.append(self.allocator, try self.parseBoundAlternatives());
        }
        return try bounds.toOwnedSlice(self.allocator);
    }

    /// One bound, or `Alt ('|' Alt)+`: alternatives the binder satisfies one
    /// of. An alternative is a bound head or any type expression, so it may
    /// introduce a binder (`$R`) or be a result list (`(R, !$E)`).
    fn parseBoundAlternatives(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        if (!self.allow_bound_alternatives) return self.parseBoundExpr();
        const tag = self.tokens.tag(self.tok);
        const opens_type = tag == .dollar or tag == .l_bracket or tag == .question or tag == .star or
            (tag == .l_paren and self.tagAfterParenGroup() == .pipe);
        const first = if (opens_type) try self.parseTypeExpr() else try self.parseBoundExpr();
        if (self.tokens.tag(self.tok) != .pipe) {
            if (opens_type) return self.failAt(first.span, "a bound alternative is followed by '|' and another alternative");
            return first;
        }
        var alternatives = std.ArrayList(*Node).empty;
        try alternatives.append(self.allocator, first);
        while (self.tokens.tag(self.tok) == .pipe) {
            self.advance(); // skip '|'
            try alternatives.append(self.allocator, try self.parseTypeExpr());
        }
        return try self.createNode(start, .{ .bound_alternatives = .{ .alternatives = try alternatives.toOwnedSlice(self.allocator) } });
    }

    /// One generic bound (specs: Generic bounds):
    /// `ProtocolHead [ '(' TypeExpr (',' TypeExpr)* ')' ]`, where the head is a
    /// bare name, an `@` name, or a name QUALIFIED by the module that owns it.
    /// The head is an ordinary name reference, NOT the closed compiler-formed
    /// set that `parseCompilerFormedType` guards:
    /// `lower/bound.zig` resolves it, and a head naming nothing is an
    /// unknown-name error there. Type arguments are full type expressions, so a
    /// bound argument may introduce its own binder with its own bounds
    /// (`@Init($V/P)`).
    fn parseBoundExpr(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        // A function-type head asks that the binder be CALLABLE at that
        // signature. The `->` belongs to the head, and the head takes no
        // argument list of its own — a later `/` opens the binder's next bound.
        if (self.tokens.tag(self.tok) == .l_paren) {
            if (self.tagAfterParenGroup() != .arrow) return self.failFnBoundWithoutArrow();
            return self.parseTypeExpr();
        }
        if (self.tokens.tag(self.tok) != .identifier and self.tokens.tag(self.tok) != .at_identifier) {
            return self.fail("expected a bound name after '/'");
        }
        var head = self.tokens.slice(self.tok);
        self.advance();
        // A head may be QUALIFIED (`$V/pkg.View`): a module reached by name owns
        // the protocol or set the bound asks about, exactly as a type
        // annotation names it. The path is carried whole; `lower/bound.zig`
        // resolves it.
        while (self.tokens.tag(self.tok) == .dot) {
            self.advance();
            if (self.tokens.tag(self.tok) != .identifier) return self.fail("expected a name after '.' in a bound head");
            const seg = self.tokens.slice(self.tok);
            self.advance();
            head = std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ head, seg }) catch head;
        }
        if (self.tokens.tag(self.tok) != .l_paren) {
            return try self.createNode(start, .{ .type_expr = .{ .name = head } });
        }
        const l_paren_loc = self.tokens.token(self.tok).loc;
        self.advance(); // skip '('
        var args = std.ArrayList(*Node).empty;
        while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
            if (args.items.len > 0) {
                try self.expect(.comma);
                if (self.tokens.tag(self.tok) == .r_paren) break;
            }
            // A bound argument may itself bind: `@Init($V/P)`.
            try args.append(self.allocator, try self.parseTypeExpr());
        }
        if (args.items.len == 0) {
            return self.failAt(l_paren_loc, try std.fmt.allocPrint(
                self.allocator,
                "the bound '{s}' has an empty type-argument list — write '{s}' for the bare head, or give it arguments",
                .{ head, head },
            ));
        }
        try self.expect(.r_paren);
        return try self.createNode(start, .{ .parameterized_type_expr = .{
            .name = head,
            .args = try args.toOwnedSlice(self.allocator),
        } });
    }

    /// A parenthesized head with no `->` — the cursor is on its `(`.
    fn failFnBoundWithoutArrow(self: *Parser) anyerror {
        const close = self.tokens.scanBalanced(self.tok, .l_paren, .r_paren) orelse
            return self.fail("a function-type head is '(params) -> R'");
        const span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(close) };
        const spelling = self.tokens.source[span.start..span.end];
        return self.failAt(span, try std.fmt.allocPrint(
            self.allocator,
            "the '->' belongs to a function-type head — write '{s} -> void' for a callable that returns nothing",
            .{spelling},
        ));
    }

    fn unknownCompilerFormedTypeMsg(self: *Parser, name: []const u8) ![]const u8 {
        const list = try contracts.compilerFormedList(self.allocator);
        return std.fmt.allocPrint(
            self.allocator,
            "unknown compiler-formed type '{s}' — the only ones are {s}",
            .{ name, list },
        );
    }

    /// The compiler-provided default-parameter value (spec: `@caller`).
    pub const caller_site_name = "@caller";

    /// The default value of the destination's type (spec: `@default`).
    pub const default_value_name = "@default";

    /// True for the `@` names the compiler FORMS — `contracts` is the single
    /// registry for both `@` classes, so the formed set and the declared set
    /// cannot drift apart.
    fn isCompilerFormedTypeName(name: []const u8) bool {
        return contracts.isCompilerFormed(name);
    }

    /// The parenthesized argument list a parameterized type head takes:
    /// `@Vector(N, T)`, `List(T)`, `Combined($R, ..sources.T)`. `current` must
    /// be at the opening `(`.
    fn parseTypeArgList(self: *Parser) anyerror![]const *Node {
        self.advance(); // skip '('
        var args = std.ArrayList(*Node).empty;
        while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
            if (args.items.len > 0) {
                try self.expect(.comma);
            }
            // Pack-spread type arg: `Combined($R, ..sources.T)`.
            if (self.tokens.tag(self.tok) == .dot_dot) {
                const sp_start = self.tokens.start(self.tok);
                self.advance(); // skip '..'
                const operand = try self.parseTypeExpr();
                try args.append(self.allocator, try self.createNode(sp_start, .{ .spread_expr = .{ .operand = operand } }));
                continue;
            }
            // An arg is either a TYPE (`f32`, `*T`, `[]u8`, `List(T)`) or a
            // compile-time integer expression in a value position — a
            // `@Vector` lane count or a generic `$N: u32` arg: `@Vector(N, f32)`,
            // `@Vector(M + 1, f32)`, `@Vector(1 << 2, f32)`. Parse the primary
            // as a literal / type, then continue as a const-int expression iff
            // an operator follows. A complete type arg is always followed by
            // `,` / `)`, so `parseBinaryRhs` is a no-op for plain types and
            // the continuation is unambiguous; `Prec.bit_or` bounds it to the
            // arithmetic, shift and bitwise tiers and the ones above them. The
            // shared evaluator folds the expression; a non-const value
            // position is diagnosed during lowering.
            var arg: *Node = undefined;
            if (self.tokens.tag(self.tok) == .dot and self.peekTag(1) == .identifier) {
                // An enum literal is a CHOICE argument — the signedness of
                // `@int(N, .signed)`. Which heads admit one, and which names
                // they admit, is resolution's; the grammar only carries it.
                const arg_start = self.tokens.start(self.tok);
                self.advance(); // skip '.'
                const choice = self.tokens.slice(self.tok);
                self.advance();
                arg = try self.createNode(arg_start, .{ .enum_literal = .{ .name = choice } });
            } else if (self.tokens.tag(self.tok) == .int_literal) {
                const arg_start = self.tokens.start(self.tok);
                const text = self.tokens.slice(self.tok);
                // Parse the full u64 range and store the bit pattern,
                // matching the main int-literal path.
                const value: i64 = @bitCast(self.parseIntLiteralText(text) orelse {
                    return self.fail("invalid integer literal in type argument");
                });
                self.advance();
                arg = try self.createNode(arg_start, .{ .int_literal = .{ .value = value } });
            } else if (self.tokens.tag(self.tok) == .char_literal) {
                // A char literal in a value position (`Buf('A')`) is a
                // compile-time integer code point — decode it the same
                // way the primary-expression path does and emit a
                // `char_literal` node (keeps the `c…` value mangle in
                // generics.zig distinct from the integer instantiation).
                const arg_start = self.tokens.start(self.tok);
                const raw = self.tokens.slice(self.tok);
                const inner = raw[1 .. raw.len - 1];
                const value = unescape.decodeCharLiteral(inner) catch |err| {
                    return self.fail(unescape.charLiteralReason(err));
                };
                self.advance();
                arg = try self.createNode(arg_start, .{ .char_literal = .{ .value = value, .raw = inner } });
            } else {
                arg = try self.parseTypeExpr();
            }
            arg = try self.parseBinaryRhs(arg, Prec.bit_or, .bit_or);
            try args.append(self.allocator, arg);
        }
        try self.expect(.r_paren);
        return try args.toOwnedSlice(self.allocator);
    }

    /// `@typeInfo(T)` plus a trailing `.kind.fields[i].member` chain, in a type
    /// position — the same call / field_access / index_expr nodes the value
    /// grammar builds for that spelling.
    fn parseTypeInfoProjection(self: *Parser, start: u32) anyerror!*Node {
        const callee = try self.createNode(start, .{ .identifier = .{ .name = self.tokens.slice(self.tok) } });
        self.advance(); // skip '@typeInfo'
        self.advance(); // skip '('
        const args = try self.allocator.alloc(*Node, 1);
        args[0] = try self.parseTypeExpr();
        try self.expect(.r_paren);
        var node = try self.createNode(start, .{ .call = .{ .callee = callee, .args = args } });
        while (true) {
            if (self.tokens.tag(self.tok) == .dot) {
                self.advance(); // skip '.'
                const member = self.dotMember() orelse return self.fail("expected a member name after '.'");
                node = try self.createNode(start, .{ .field_access = .{ .object = node, .field = member.name, .field_is_raw = member.is_raw } });
            } else if (self.tokens.tag(self.tok) == .l_bracket) {
                self.advance(); // skip '['
                const index = try self.parseExpr();
                try self.expect(.r_bracket);
                node = try self.createNode(start, .{ .index_expr = .{ .object = node, .index = index } });
            } else break;
        }
        return node;
    }

    fn parseCompilerFormedType(self: *Parser, start: u32) anyerror!*Node {
        const name_idx = self.tok;
        const name = self.tokens.slice(name_idx);
        self.advance();
        const contract = contracts.find(name);
        const spelling = if (contracts.isTypeConstructor(name) or
            (contract != null and contract.?.kind == .compiler_formed))
            contract.?.spelling
        else
            return self.failAt(self.tokens.token(name_idx).loc, try self.unknownCompilerFormedTypeMsg(name));
        // A bound-only contract names a constraint: its implementors are minted
        // per formation site, so no type position can name one.
        if (contract.?.bound_only) {
            return self.failAt(self.tokens.token(name_idx).loc, try std.fmt.allocPrint(
                self.allocator,
                "'{s}' is a generic bound, not a type — write the parameter as '{s}'",
                .{ spelling, contract.?.bound_spelling },
            ));
        }
        if (self.tokens.tag(self.tok) != .l_paren) {
            return self.failAt(self.tokens.token(name_idx).loc, try std.fmt.allocPrint(
                self.allocator,
                "'{s}' needs its type argument: write '{s}'",
                .{ name, spelling },
            ));
        }
        return try self.createNode(start, .{ .parameterized_type_expr = .{
            .name = name,
            .args = try self.parseTypeArgList(),
        } });
    }

    /// Which body a `set_members` list sits in — it picks the member spellings
    /// admitted and the nouns the rejections use.
    const SetKind = enum {
        enum_variant,
        enum_flag,
        error_member,

        fn nameExpected(self: SetKind) []const u8 {
            return switch (self) {
                .enum_variant, .enum_flag => "expected variant name",
                .error_member => "expected error set member name",
            };
        }

        fn privateReject(self: SetKind) []const u8 {
            return switch (self) {
                .enum_variant, .enum_flag => "'private' is not allowed on an enum case",
                .error_member => "'private' is not allowed on an error set member",
            };
        }
    };

    const SetMembers = struct {
        names: []const []const u8,
        name_starts: []const u32,
        /// The `NAME = else;` member, enum variants only.
        else_name: ?[]const u8 = null,
        else_name_start: u32 = 0,
        /// Payload type per member, or null; empty when no member carries one.
        payloads: []const ?*Node,
        /// Explicit discriminant per member, or null; empty when none is written.
        values: []const ?*Node,
        /// Payload default per member (`expr` or `---`), or null; empty when
        /// none is written. Enum variants only.
        payload_defaults: []const ?*Node,
    };

    /// `set_members = set_member (';' set_member)* ';'?`, where a member is
    /// `IDENT ('=' (expr | 'else'))? (':' type ('=' expr)?)?` — the grammar an
    /// enum's variants and an error set's members share; the `=` parts (the
    /// stated tag, or `else` for the member the rest of the backing integer
    /// reaches, and the payload's default after its type) are the enum's
    /// alone. Stops at the closing `}`, which the caller consumes.
    fn parseSetMembers(self: *Parser, kind: SetKind) anyerror!SetMembers {
        var names = std.ArrayList([]const u8).empty;
        var name_starts = std.ArrayList(u32).empty;
        var payloads = std.ArrayList(?*Node).empty;
        var values = std.ArrayList(?*Node).empty;
        var payload_defaults = std.ArrayList(?*Node).empty;
        var has_payload = false;
        var has_value = false;
        var has_payload_default = false;
        var else_name: ?[]const u8 = null;
        var else_name_start: u32 = 0;
        while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
            if (self.tokens.tag(self.tok) == .kw_private) {
                return self.fail(kind.privateReject());
            }
            if (!self.isMemberDeclName()) {
                return self.failMemberDeclName(kind.nameExpected());
            }
            if (else_name) |en| if (std.mem.eql(u8, en, self.tokens.slice(self.tok))) return self.fail("the 'else' member's name is a variant's");
            const name = self.tokens.slice(self.tok);
            const name_start = self.tokens.start(self.tok);
            self.advance();
            var value: ?*Node = null;
            if (self.tokens.tag(self.tok) == .equal) {
                if (kind == .error_member) {
                    return self.fail("an error set member takes no explicit value — its identity is the pair (set, tag)");
                }
                self.advance();
                if (self.tokens.tag(self.tok) == .kw_else) {
                    if (kind != .enum_variant) return self.fail("an 'else' member belongs to an enum with an integer backing type");
                    if (else_name != null) return self.fail("an enum has one 'else' member");
                    for (names.items) |taken| if (std.mem.eql(u8, taken, name)) return self.failAt(.{ .start = name_start, .end = name_start + @as(u32, @intCast(name.len)) }, "the 'else' member's name is a variant's");
                    else_name = name;
                    else_name_start = name_start;
                    self.advance();
                    try self.expectMemberSemicolon();
                    continue;
                }
                value = try self.parseExpr();
                has_value = true;
            }
            var payload: ?*Node = null;
            var payload_default: ?*Node = null;
            if (self.tokens.tag(self.tok) == .colon) {
                if (kind == .enum_flag) {
                    return self.fail("flags enum variants cannot have payloads");
                }
                self.advance();
                payload = try self.parseTypeExpr();
                has_payload = true;
                if (kind == .enum_variant and self.tokens.tag(self.tok) == .equal) {
                    self.advance();
                    payload_default = try self.parseExpr();
                    has_payload_default = true;
                }
            }
            try names.append(self.allocator, name);
            try name_starts.append(self.allocator, name_start);
            try values.append(self.allocator, value);
            try payloads.append(self.allocator, payload);
            try payload_defaults.append(self.allocator, payload_default);
            try self.expectMemberSemicolon();
        }
        return .{
            .names = try names.toOwnedSlice(self.allocator),
            .name_starts = try name_starts.toOwnedSlice(self.allocator),
            .else_name = else_name,
            .else_name_start = else_name_start,
            .payloads = if (has_payload) try payloads.toOwnedSlice(self.allocator) else &.{},
            .values = if (has_value) try values.toOwnedSlice(self.allocator) else &.{},
            .payload_defaults = if (has_payload_default) try payload_defaults.toOwnedSlice(self.allocator) else &.{},
        };
    }

    fn parseEnumDecl(self: *Parser, name: []const u8, start_pos: u32, name_is_raw: bool) anyerror!*Node {
        self.advance(); // skip 'enum'

        // Check for 'flags' modifier: enum flags { ... }
        var is_flags = false;
        if (self.tokens.tag(self.tok) == .identifier and std.mem.eql(u8, self.tokens.slice(self.tok), "flags")) {
            is_flags = true;
            self.advance();
        }

        // Check for optional backing type: enum u8 { ... } or enum flags u32 { ... }
        var backing_type: ?*Node = null;
        if (self.tokens.tag(self.tok) != .l_brace) {
            backing_type = try self.parseTypeExpr();
        }

        try self.expect(.l_brace);
        const saved_body_name = self.type_body_name;
        self.type_body_name = .{ .name = name, .is_raw = name_is_raw };
        defer self.type_body_name = saved_body_name;
        const members = try self.parseSetMembers(if (is_flags) .enum_flag else .enum_variant);
        try self.expect(.r_brace);
        // Always produce enum_decl; variant_types distinguishes payload-less from payload-bearing
        return try self.createNode(start_pos, .{ .enum_decl = .{
            .name = name,
            .variant_names = members.names,
            .variant_name_starts = members.name_starts,
            .variant_types = members.payloads,
            .variant_defaults = members.payload_defaults,
            .is_flags = is_flags,
            .variant_values = members.values,
            .else_name = members.else_name,
            .else_name_start = members.else_name_start,
            .backing_type = backing_type,
            .is_raw = name_is_raw,
        } });
    }

    /// `'error' '{' set_members? '}'` — an inline set, from the keyword through
    /// its closing brace.
    fn parseErrorSetBody(self: *Parser) anyerror!SetMembers {
        self.advance(); // skip 'error'
        try self.expect(.l_brace);
        const members = try self.parseSetMembers(.error_member);
        try self.expect(.r_brace);
        return members;
    }

    fn errorSetNode(self: *Parser, name: []const u8, start_pos: u32, name_is_raw: bool, members: SetMembers) anyerror!*Node {
        return try self.createNode(start_pos, .{ .error_set_decl = .{
            .name = name,
            .tag_names = members.names,
            .tag_name_starts = members.name_starts,
            .tag_types = members.payloads,
            .is_raw = name_is_raw,
        } });
    }

    fn parseUnionDecl(self: *Parser, name: []const u8, start_pos: u32, name_is_raw: bool) anyerror!*Node {
        self.advance(); // skip 'union'
        try self.expect(.l_brace);
        const saved_body_name = self.type_body_name;
        self.type_body_name = .{ .name = name, .is_raw = name_is_raw };
        defer self.type_body_name = saved_body_name;
        var field_names = std.ArrayList([]const u8).empty;
        var field_name_starts = std.ArrayList(u32).empty;
        var field_types = std.ArrayList(*Node).empty;
        var anon_idx: u32 = 0;
        while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
            // Anonymous struct field: struct { x, y: f32; };
            if (self.tokens.tag(self.tok) == .kw_private) {
                return self.fail("'private' is not allowed on a union field");
            }
            if (self.tokens.tag(self.tok) == .kw_struct) {
                const anon_field = try std.fmt.allocPrint(self.allocator, "__anon_{d}", .{anon_idx});
                anon_idx += 1;
                const anon_struct_name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ name, anon_field });
                const struct_node = try self.parseStructDecl(anon_struct_name, self.tokens.start(self.tok), false);
                try field_names.append(self.allocator, anon_field);
                try field_name_starts.append(self.allocator, ast.no_source_start);
                try field_types.append(self.allocator, struct_node);
                try self.expectMemberSemicolon();
                continue;
            }
            if (self.tokens.tag(self.tok) != .identifier) {
                return self.fail("expected field name or 'struct'");
            }
            try field_names.append(self.allocator, self.tokens.slice(self.tok));
            try field_name_starts.append(self.allocator, self.tokens.start(self.tok));
            self.advance();
            if (self.tokens.tag(self.tok) != .colon) {
                return self.fail("union fields must have a type");
            }
            self.advance();
            const ftype = try self.parseTypeExpr();
            try field_types.append(self.allocator, ftype);
            try self.expectMemberSemicolon();
        }
        try self.expect(.r_brace);
        return try self.createNode(start_pos, .{ .union_decl = .{
            .name = name,
            .field_names = try field_names.toOwnedSlice(self.allocator),
            .field_name_starts = try field_name_starts.toOwnedSlice(self.allocator),
            .field_types = try field_types.toOwnedSlice(self.allocator),
            .is_raw = name_is_raw,
        } });
    }

    fn parseStructDecl(self: *Parser, name: []const u8, start_pos: u32, name_is_raw: bool) anyerror!*Node {
        self.advance(); // skip 'struct'
        return self.parseStructTail(name, start_pos, name_is_raw, null, null);
    }

    /// Everything after the declaration's head word. `open_variant_of` names the
    /// set a `@OpenVariant(P)` head bound this declaration to: the body grammar is
    /// the struct grammar, because a variant IS a struct.
    fn parseStructTail(
        self: *Parser,
        name: []const u8,
        start_pos: u32,
        name_is_raw: bool,
        open_variant_of: ?[]const u8,
        open_variant_span: ?ast.Span,
    ) anyerror!*Node {

        // Optional `struct @abi(.c) @extern(LIB) { … }` attributes, in either
        // order.
        var struct_abi: ?ast.ABI = null;
        var struct_linkage: ?Linkage = null;
        while (true) switch (self.tokens.tag(self.tok)) {
            .at_abi => {
                if (struct_abi != null) return self.fail("a struct takes one '@abi(…)'");
                const abi_start = self.tokens.start(self.tok);
                struct_abi = try self.parseOptionalAbi();
                if (struct_abi == .win64)
                    return self.failAt(.{ .start = abi_start, .end = self.tokens.start(self.tok) }, "'@abi(.win64)' is a calling convention: a struct takes '@abi(.c)'");
            },
            .at_extern, .at_export => {
                if (struct_linkage != null) return self.fail("a struct takes one '@extern(…)' or '@export(…)'");
                struct_linkage = try self.parseLinkage(.lib);
            },
            else => break,
        };
        const struct_extern_lib: ?[]const u8 = if (struct_linkage) |l| l.lib else null;

        // Optional type params: struct($N: u32, $T: Type) { ... }
        var type_params = std.ArrayList(ast.StructTypeParam).empty;
        if (self.tokens.tag(self.tok) == .l_paren) {
            self.advance(); // skip '('
            while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
                if (type_params.items.len > 0) {
                    try self.expect(.comma);
                    if (self.tokens.tag(self.tok) == .r_paren) break;
                }
                // Optional leading `..` — a pack type-param `..$Ts: []Type`
                // (must be the last param; binds the remaining type args).
                var is_variadic = false;
                if (self.tokens.tag(self.tok) == .dot_dot) {
                    is_variadic = true;
                    self.advance();
                }
                // Expect $name : constraint
                try self.expect(.dollar);
                if (self.tokens.tag(self.tok) != .identifier) {
                    return self.fail("expected type parameter name after '$'");
                }
                const param_name = self.tokens.slice(self.tok);
                self.advance();
                try self.expect(.colon);
                const constraint = try self.parseTypeExpr();
                // Bounds on the explicit form: `$T: Type/Eq/Hashable`.
                const pc: []const *Node = if (constraint.data == .type_expr and constraint.data.type_expr.namesKind())
                    try self.parseBoundList()
                else
                    &.{};
                try type_params.append(self.allocator, .{ .name = param_name, .constraint = constraint, .protocol_constraints = pc, .is_variadic = is_variadic });
            }
            try self.expect(.r_paren);
        }

        try self.expect(.l_brace);

        // Set struct type params context so method params can reference T without $
        var tp_names = std.ArrayList([]const u8).empty;
        for (type_params.items) |tp| try tp_names.append(self.allocator, tp.name);
        const saved_struct_type_params = self.struct_type_params;
        self.struct_type_params = tp_names.items;
        defer self.struct_type_params = saved_struct_type_params;
        const saved_body_name = self.type_body_name;
        self.type_body_name = .{ .name = name, .is_raw = name_is_raw };
        defer self.type_body_name = saved_body_name;

        var field_names = std.ArrayList([]const u8).empty;
        var field_name_starts = std.ArrayList(u32).empty;
        var field_types = std.ArrayList(?*Node).empty;
        var field_defaults = std.ArrayList(?*Node).empty;
        var field_visibilities = std.ArrayList(ast.Visibility).empty;
        var methods = std.ArrayList(*Node).empty;
        var constants = std.ArrayList(*Node).empty;

        while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
            // Method declaration: name :: (params) -> type { body }
            if (self.isMemberDeclName() and self.peekNext() == .colon_colon) {
                const method_start = self.tokens.start(self.tok);
                const method_name = self.tokens.slice(self.tok);
                const method_name_span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
                const method_is_raw = self.tokens.flagsOf(self.tok).is_raw;
                self.advance(); // skip name
                self.advance(); // skip ::
                if (self.tokens.tag(self.tok) == .l_paren and self.isFunctionDef()) {
                    try methods.append(self.allocator, try self.parseFnDecl(method_name, method_name_span, method_is_raw, method_start));
                } else if (name[0] == '@' and self.tokens.tag(self.tok) == .l_paren) {
                    // A bodyless signature in an `@` struct is an intrinsic
                    // method (§Intrinsics): the type's sigil covers its members.
                    try methods.append(self.allocator, try self.parseAtFnDecl(method_name, method_name_span, method_start, method_is_raw));
                } else {
                    // Non-function constant: name :: value;
                    const value = try self.parseExpr();
                    try self.expectMemberSemicolon();
                    try constants.append(self.allocator, try self.createNode(method_start, .{ .const_decl = .{
                        .name = method_name,
                        .type_annotation = null,
                        .value = value,
                        .name_span = method_name_span,
                        .is_raw = method_is_raw,
                    } }));
                }
                continue;
            }

            // Parse field group: [private] name1, name2, ...: type (= default)?;
            // Or typed constant: name :Type: value;
            var field_vis: ast.Visibility = .public;
            if (self.tokens.tag(self.tok) == .kw_private) {
                // Privacy authority is the file that declares the struct type.
                // An anonymous body is interned by shape, so its type has no
                // single declaring file to answer to.
                if (std.mem.startsWith(u8, name, "__anon")) {
                    return self.fail("'private' is not allowed on an anonymous struct field");
                }
                if (self.peekNext() == .kw_private) {
                    self.advance();
                    return self.fail("duplicate 'private'");
                }
                self.advance();
                if (self.isMemberDeclName() and self.peekNext() == .colon_colon) {
                    return self.fail("'private' is not allowed on a struct method or constant");
                }
                field_vis = .private;
            }

            var group_names = std.ArrayList([]const u8).empty;
            var group_starts = std.ArrayList(u32).empty;

            if (self.tokens.tag(self.tok) == .dot_dot) {
                if (field_vis == .private) return self.fail("'private' is not allowed on a spread member");
                const sp_start = self.tokens.start(self.tok);
                self.advance();
                const operand = try self.parseTypeExpr();
                const spread = try self.createNode(sp_start, .{ .spread_expr = .{ .operand = operand } });
                try field_names.append(self.allocator, "");
                try field_name_starts.append(self.allocator, sp_start);
                try field_types.append(self.allocator, spread);
                try field_defaults.append(self.allocator, null);
                try field_visibilities.append(self.allocator, field_vis);
                try self.expectMemberSemicolon();
                continue;
            }
            if (!self.isMemberDeclName()) {
                return self.failMemberDeclName(if (field_vis == .private)
                    "expected field name after 'private'"
                else
                    "expected field name in struct");
            }
            const field_start = self.tokens.start(self.tok);
            // Captured for the single-name typed-const path (`name :Type: value`)
            // below: a struct-body const binds a name like any other decl, so
            // its name_span + raw flag must travel to the `const_decl` node
            // (finding 1 — they were being dropped to a 1:1 caret / false
            // reserved-name reject).
            const field_name_span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
            const field_is_raw = self.tokens.flagsOf(self.tok).is_raw;
            try group_names.append(self.allocator, self.tokens.slice(self.tok));
            try group_starts.append(self.allocator, self.tokens.start(self.tok));
            self.advance();

            while (self.tokens.tag(self.tok) == .comma) {
                self.advance(); // skip ','
                if (!self.isMemberDeclName()) {
                    return self.failMemberDeclName("expected field name after ','");
                }
                try group_names.append(self.allocator, self.tokens.slice(self.tok));
                try group_starts.append(self.allocator, self.tokens.start(self.tok));
                self.advance();
            }

            // `name := value;` — the field's type is its default's.
            if (self.tokens.tag(self.tok) == .colon_equal) {
                if (group_names.items.len != 1) {
                    return self.fail("':=' declares one field; a group of fields shares a written type");
                }
                self.advance();
                const default_val = try self.parseExpr();
                const actual_name = if (std.mem.eql(u8, group_names.items[0], "_"))
                    try std.fmt.allocPrint(self.allocator, "_{d}", .{field_names.items.len})
                else
                    group_names.items[0];
                try field_names.append(self.allocator, actual_name);
                try field_name_starts.append(self.allocator, field_start);
                try field_types.append(self.allocator, null);
                try field_defaults.append(self.allocator, default_val);
                try field_visibilities.append(self.allocator, field_vis);
                try self.expectMemberSemicolon();
                continue;
            }

            try self.expect(.colon);
            const field_type = try self.parseTypeExpr();

            // Typed constant: name :Type: value; (second colon after type)
            if (self.tokens.tag(self.tok) == .colon and group_names.items.len == 1) {
                if (field_vis == .private) {
                    return self.fail("'private' is not allowed on a struct constant");
                }
                self.advance(); // skip second ':'
                const value = try self.parseExpr();
                try self.expectMemberSemicolon();
                try constants.append(self.allocator, try self.createNode(field_start, .{ .const_decl = .{
                    .name = group_names.items[0],
                    .type_annotation = field_type,
                    .value = value,
                    .name_span = field_name_span,
                    .is_raw = field_is_raw,
                } }));
                continue;
            }

            // Check for default value: = expr
            var default_val: ?*Node = null;
            if (self.tokens.tag(self.tok) == .equal) {
                self.advance();
                default_val = try self.parseExpr();
            }

            // All names in the group share the same type and default
            for (group_names.items, group_starts.items) |fname, fstart| {
                // `_` is an ignore identifier — auto-rename to unique internal name
                const actual_name = if (std.mem.eql(u8, fname, "_"))
                    try std.fmt.allocPrint(self.allocator, "_{d}", .{field_names.items.len})
                else
                    fname;
                try field_names.append(self.allocator, actual_name);
                try field_name_starts.append(self.allocator, fstart);
                try field_types.append(self.allocator, field_type);
                try field_defaults.append(self.allocator, default_val);
                try field_visibilities.append(self.allocator, field_vis);
            }

            try self.expectMemberSemicolon();
        }
        try self.expect(.r_brace);

        return try self.createNode(start_pos, .{ .struct_decl = .{
            .name = name,
            .field_names = try field_names.toOwnedSlice(self.allocator),
            .field_name_starts = try field_name_starts.toOwnedSlice(self.allocator),
            .field_types = try field_types.toOwnedSlice(self.allocator),
            .field_defaults = try field_defaults.toOwnedSlice(self.allocator),
            .field_visibilities = try field_visibilities.toOwnedSlice(self.allocator),
            .type_params = try type_params.toOwnedSlice(self.allocator),
            .methods = try methods.toOwnedSlice(self.allocator),
            .constants = try constants.toOwnedSlice(self.allocator),
            .abi = struct_abi orelse .default,
            .extern_lib = struct_extern_lib,
            .is_raw = name_is_raw,
            .open_variant_of = open_variant_of,
            .open_variant_span = open_variant_span,
        } });
    }

    /// `V :: @OpenVariant(P) [($T: Type)] { fields + the set's methods }`.
    fn parseOpenVariantDecl(self: *Parser, name: []const u8, start_pos: u32, name_is_raw: bool) anyerror!*Node {
        self.advance(); // skip '@OpenVariant'
        try self.expect(.l_paren);
        const set_idx = self.tok;
        if (self.tokens.tag(self.tok) != .identifier) {
            return self.fail("expected the open set's name in '@OpenVariant(…)'");
        }
        var set_name = self.tokens.slice(set_idx);
        self.advance();
        // The head may be QUALIFIED (`@OpenVariant(pkg.View)`): the set a module
        // reached by name declares. The path is carried whole; `lower/open_set.zig`
        // resolves it from this declaration's own file.
        var head_end = self.tokens.end(set_idx);
        while (self.tokens.tag(self.tok) == .dot) {
            self.advance();
            if (self.tokens.tag(self.tok) != .identifier) {
                return self.fail("expected a name after '.' in the open set's name");
            }
            const seg_idx = self.tok;
            self.advance();
            set_name = std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ set_name, self.tokens.slice(seg_idx) }) catch set_name;
            head_end = self.tokens.end(seg_idx);
        }
        try self.expect(.r_paren);
        return self.parseStructTail(name, start_pos, name_is_raw, set_name, .{ .start = self.tokens.start(set_idx), .end = head_end });
    }

    /// `P :: @OpenSet(.{ max = …, align = … }) { required methods }`.
    fn parseOpenSetDecl(self: *Parser, name: []const u8, start_pos: u32, name_is_raw: bool) anyerror!*Node {
        self.advance(); // skip '@OpenSet'
        try self.expect(.l_paren);
        const opt_start = self.tokens.start(self.tok);
        const options = try self.parseExpr();
        const opt_end = self.tokens.end(self.tok);
        try self.expect(.r_paren);
        try self.expect(.l_brace);

        var methods = std.ArrayList(ast.ProtocolMethodDecl).empty;
        try self.parseRequiredMethods(&methods);
        try self.expect(.r_brace);

        return try self.createNode(start_pos, .{ .open_set_decl = .{
            .name = name,
            .methods = try methods.toOwnedSlice(self.allocator),
            .options = options,
            .options_span = .{ .start = opt_start, .end = opt_end },
            .is_raw = name_is_raw,
        } });
    }

    /// The shared `{ name :: (params) -> T; … }` member list of a protocol and of
    /// an open set: both declare REQUIRED methods, with `Self` denoting the
    /// implementing type, and both monomorphize them per member.
    fn parseRequiredMethods(self: *Parser, methods: *std.ArrayList(ast.ProtocolMethodDecl)) anyerror!void {
        while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
            // Method: name :: (params) -> type;  or  name :: (params) -> type { body }
            if (!self.isMemberDeclName()) {
                return self.failMemberDeclName("expected method name in the body");
            }
            const method_name = self.tokens.slice(self.tok);
            const method_name_span: ast.Span = .{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
            self.advance();
            try self.expect(.colon_colon);
            try self.expect(.l_paren);

            var param_types = std.ArrayList(*Node).empty;
            var param_names = std.ArrayList([]const u8).empty;
            var param_name_spans = std.ArrayList(ast.Span).empty;
            var param_name_is_raw = std.ArrayList(bool).empty;
            var param_defaults = std.ArrayList(?*Node).empty;

            while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
                if (param_types.items.len > 0) {
                    try self.expect(.comma);
                    if (self.tokens.tag(self.tok) == .r_paren) break;
                }
                // Parse: name: type
                if (self.tokens.tag(self.tok) != .identifier and self.tokens.tag(self.tok) != .kw_Self) {
                    return self.fail("expected parameter name in the method");
                }
                const pname = self.tokens.slice(self.tok);
                try param_name_spans.append(self.allocator, .{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) });
                try param_name_is_raw.append(self.allocator, self.tokens.flagsOf(self.tok).is_raw);
                self.advance();
                try self.expect(.colon);
                const ptype = try self.parseTypeExpr();
                // A default, as a function parameter takes one.
                var pdefault: ?*Node = null;
                if (self.tokens.tag(self.tok) == .equal) {
                    self.advance();
                    const saved_in_default = self.in_param_default;
                    self.in_param_default = true;
                    defer self.in_param_default = saved_in_default;
                    pdefault = try self.parseBinary(Prec.none, .bit_or);
                }
                try param_names.append(self.allocator, pname);
                try param_types.append(self.allocator, ptype);
                try param_defaults.append(self.allocator, pdefault);
            }
            try self.expect(.r_paren);

            // Every constraint, interface, or open-set method must declare its receiver EXPLICITLY as the
            // first parameter — `self: *Self` (or `self: Self`) — matching how
            // `impl` methods and ordinary methods are written, so no listed
            // param is ambiguous between receiver and extra arg. The receiver
            // is validated and then stripped here, so downstream lowering sees
            // only the EXTRA-arg params.
            if (param_names.items.len == 0 or !std.mem.eql(u8, param_names.items[0], "self")) {
                return self.fail("a method must declare its receiver as the first parameter: `self: *Self` (or `self: Self`)");
            }
            const receiver_is_pointer = blk: {
                const rtype = param_types.items[0];
                const is_self_val = rtype.data == .type_expr and rtype.data.type_expr.namesSelf();
                const is_self_ptr = rtype.data == .pointer_type_expr and
                    rtype.data.pointer_type_expr.pointee_type.data == .type_expr and
                    rtype.data.pointer_type_expr.pointee_type.data.type_expr.namesSelf();
                if (!is_self_val and !is_self_ptr) {
                    return self.fail("method receiver must be typed `*Self` or `Self`");
                }
                break :blk is_self_ptr;
            };

            // Optional return type
            var return_type: ?*Node = null;
            if (self.tokens.tag(self.tok) == .arrow) {
                self.advance();
                return_type = try self.parseFnReturnType();
            }

            // Optional body (default method) or semicolon
            var default_body: ?*Node = null;
            if (self.tokens.tag(self.tok) == .l_brace) {
                default_body = try self.parseBlock();
            } else {
                if (self.tokens.tag(self.tok) == .semicolon) self.advance();
            }

            // Strip the receiver (index 0) — the method's stored params are the
            // extra args only.
            const all_param_types = try param_types.toOwnedSlice(self.allocator);
            const all_param_names = try param_names.toOwnedSlice(self.allocator);
            const all_param_name_spans = try param_name_spans.toOwnedSlice(self.allocator);
            const all_param_name_is_raw = try param_name_is_raw.toOwnedSlice(self.allocator);
            const all_param_defaults = try param_defaults.toOwnedSlice(self.allocator);

            try methods.append(self.allocator, .{
                .name = method_name,
                .name_span = method_name_span,
                .params = all_param_types[1..],
                .param_names = all_param_names[1..],
                .param_name_spans = all_param_name_spans[1..],
                .param_name_is_raw = all_param_name_is_raw[1..],
                .param_defaults = all_param_defaults[1..],
                .receiver_is_pointer = receiver_is_pointer,
                .return_type = return_type,
                .default_body = default_body,
            });
        }
    }

    fn parseProtocolDecl(self: *Parser, name: []const u8, start_pos: u32, name_is_raw: bool, kind: ast.ProtocolKind) anyerror!*Node {
        const head_word = self.tokens.slice(self.tok);
        self.advance(); // skip the head word

        // Optional type params: `constraint(Target: Type, U: Type) { ... }`.
        // Names are introduced without a `$` sigil (unlike struct's $T) because
        // the parens after the head word already mark this as a parameter list.
        var type_params = std.ArrayList(ast.StructTypeParam).empty;
        if (self.tokens.tag(self.tok) == .l_paren) {
            self.advance(); // skip '('
            while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
                if (type_params.items.len > 0) {
                    try self.expect(.comma);
                    if (self.tokens.tag(self.tok) == .r_paren) break;
                }
                if (self.tokens.tag(self.tok) != .identifier) {
                    return self.failFmt("expected type parameter name in the '{s}' header", .{head_word});
                }
                const param_name = self.tokens.slice(self.tok);
                self.advance();
                try self.expect(.colon);
                const constraint = try self.parseTypeExpr();
                try type_params.append(self.allocator, .{ .name = param_name, .constraint = constraint });
            }
            try self.expect(.r_paren);
        }

        try self.expect(.l_brace);

        // Push type-param names into scope so method signatures can refer to them
        // bare (e.g. `convert :: () -> Target` resolves Target as a generic type expr).
        var tp_names = std.ArrayList([]const u8).empty;
        for (type_params.items) |tp| try tp_names.append(self.allocator, tp.name);
        const saved_struct_type_params = self.struct_type_params;
        self.struct_type_params = tp_names.items;
        defer self.struct_type_params = saved_struct_type_params;

        var methods = std.ArrayList(ast.ProtocolMethodDecl).empty;

        try self.parseRequiredMethods(&methods);

        try self.expect(.r_brace);

        return try self.createNode(start_pos, .{ .protocol_decl = .{
            .name = name,
            .methods = try methods.toOwnedSlice(self.allocator),
            .kind = kind,
            .type_params = try type_params.toOwnedSlice(self.allocator),
            .is_raw = name_is_raw,
        } });
    }

    fn parseRuntimeAlias(self: *Parser) ![]const u8 {
        if (self.tokens.tag(self.tok) != .identifier) {
            return self.fail("expected a type alias after '='");
        }
        const alias = self.tokens.slice(self.tok);
        self.advance();
        return alias;
    }

    fn parseRuntimeAliasPack(self: *Parser, out: *std.ArrayList([]const u8)) !void {
        if (self.tokens.tag(self.tok) != .dot) {
            return self.fail("expected '.[…]' after 'implements ='");
        }
        self.advance();
        try self.expect(.l_bracket);
        while (self.tokens.tag(self.tok) != .r_bracket and self.tokens.tag(self.tok) != .eof) {
            if (out.items.len > 0) {
                try self.expect(.comma);
                if (self.tokens.tag(self.tok) == .r_bracket) break;
            }
            if (self.tokens.tag(self.tok) != .identifier) {
                return self.fail("expected type alias in '.[…]'");
            }
            try out.append(self.allocator, self.tokens.slice(self.tok));
            self.advance();
        }
        try self.expect(.r_bracket);
        if (out.items.len == 0) return self.fail("expected at least one type alias in '.[…]'");
    }

    const ObjcPropertyParsed = struct { payload: *Node, modifiers: []const []const u8 };

    fn parseObjcPropertyType(self: *Parser) !ObjcPropertyParsed {
        self.advance(); // skip @ObjcProperty
        try self.expect(.l_paren);
        const payload = try self.parseTypeExpr();
        var mods = std.ArrayList([]const u8).empty;
        while (self.tokens.tag(self.tok) == .comma) {
            self.advance();
            if (self.tokens.tag(self.tok) == .r_paren) break;
            if (self.tokens.tag(self.tok) != .identifier) {
                return self.fail("expected 'ownership', 'access', 'atomic', 'getter', or 'setter'");
            }
            const key = self.tokens.slice(self.tok);
            self.advance();
            try self.expect(.equal);
            if (std.mem.eql(u8, key, "ownership") or std.mem.eql(u8, key, "access")) {
                if (self.tokens.tag(self.tok) != .identifier) {
                    return self.fail("expected an identifier after '='");
                }
                try mods.append(self.allocator, self.tokens.slice(self.tok));
                self.advance();
            } else if (std.mem.eql(u8, key, "atomic")) {
                if (self.tokens.tag(self.tok) == .kw_false) {
                    try mods.append(self.allocator, "nonatomic");
                    self.advance();
                } else if (self.tokens.tag(self.tok) == .kw_true) {
                    try mods.append(self.allocator, "atomic");
                    self.advance();
                } else {
                    return self.fail("expected true or false after 'atomic ='");
                }
            } else if (std.mem.eql(u8, key, "getter") or std.mem.eql(u8, key, "setter")) {
                if (self.tokens.tag(self.tok) != .string_literal) {
                    return self.fail("expected a string literal after '='");
                }
                // Stored as the bare key; the string is consumed. ARC does not read getter/setter names.
                _ = self.tokens.slice(self.tok);
                self.advance();
                try mods.append(self.allocator, key);
            } else {
                return self.fail("expected 'ownership', 'access', 'atomic', 'getter', or 'setter'");
            }
        }
        try self.expect(.r_paren);
        return .{ .payload = payload, .modifiers = try mods.toOwnedSlice(self.allocator) };
    }

    fn parseObjcMethodNote(self: *Parser) ![]const u8 {
        self.advance(); // skip @ObjcMethod
        try self.expect(.l_paren);
        if (self.tokens.tag(self.tok) != .identifier or !std.mem.eql(u8, self.tokens.slice(self.tok), "selector")) {
            return self.fail("expected 'selector =' after '@ObjcMethod('");
        }
        self.advance();
        try self.expect(.equal);
        if (self.tokens.tag(self.tok) != .string_literal) {
            return self.fail("expected string literal after 'selector ='");
        }
        const raw = self.tokens.slice(self.tok);
        const sel = raw[1 .. raw.len - 1];
        self.advance();
        try self.expect(.r_paren);
        return sel;
    }

    const JniMethodNote = struct {
        descriptor: ?[]const u8 = null,
        annotation: ?[]const u8 = null,
    };

    fn parseJniMethodNote(self: *Parser) !JniMethodNote {
        self.advance(); // skip @JniMethod
        try self.expect(.l_paren);
        const key = if (self.tokens.tag(self.tok) == .identifier) self.tokens.slice(self.tok) else "";
        const is_descriptor = std.mem.eql(u8, key, "descriptor");
        if (!is_descriptor and !std.mem.eql(u8, key, "annotation")) {
            return self.fail("expected 'descriptor =' or 'annotation =' after '@JniMethod('");
        }
        self.advance();
        try self.expect(.equal);
        if (self.tokens.tag(self.tok) != .string_literal) {
            return self.fail(if (is_descriptor) "expected string literal after 'descriptor ='" else "expected string literal after 'annotation ='");
        }
        const raw = self.tokens.slice(self.tok);
        const text = raw[1 .. raw.len - 1];
        self.advance();
        try self.expect(.r_paren);
        return if (is_descriptor) .{ .descriptor = text } else .{ .annotation = text };
    }

    fn peekTag(self: *Parser, offset: usize) Tag {
        return self.tokens.tag(self.tokens.peek(self.tok, @intCast(offset)));
    }

    /// With `current` on the token after `::`: which protocol head this is, or
    /// null when the slot holds anything else. The head word is contextual, so
    /// the body brace — after the optional parameter list — is what decides.
    fn protocolHeadKind(self: *Parser) ?ast.ProtocolKind {
        if (self.tokens.tag(self.tok) != .identifier) return null;
        if (self.tokens.flagsOf(self.tok).is_raw) return null;
        const word = self.tokens.slice(self.tok);
        const kind: ast.ProtocolKind = if (std.mem.eql(u8, word, "constraint"))
            .constraint
        else if (std.mem.eql(u8, word, "interface"))
            .erased
        else
            return null;
        const after = self.tokens.next(self.tok);
        const body = switch (self.tokens.tag(after)) {
            .l_brace => after,
            .l_paren => self.tokens.next(self.tokens.scanBalanced(after, .l_paren, .r_paren) orelse return null),
            else => return null,
        };
        if (self.tokens.tag(body) != .l_brace) return null;
        return kind;
    }

    fn runtimeKindForAtName(_: *Parser, at_name: []const u8) ?ast.RuntimeKind {
        if (std.mem.eql(u8, at_name, contracts.jni_class_head)) return .jni_class;
        if (std.mem.eql(u8, at_name, contracts.jni_interface_head)) return .jni_interface;
        if (std.mem.eql(u8, at_name, contracts.objc_class_head)) return .objc_class;
        if (std.mem.eql(u8, at_name, contracts.objc_protocol_head)) return .objc_protocol;
        if (std.mem.eql(u8, at_name, contracts.swift_class_head)) return .swift_class;
        if (std.mem.eql(u8, at_name, contracts.swift_struct_head)) return .swift_struct;
        if (std.mem.eql(u8, at_name, contracts.swift_protocol_head)) return .swift_protocol;
        return null;
    }

    fn parseRuntimeClassDecl(self: *Parser, name: []const u8, start_pos: u32, runtime: ast.RuntimeKind, name_is_raw: bool) anyerror!*Node {
        self.advance(); // skip @JniClass / @ObjcClass / …

        try self.expect(.l_paren);
        if (self.tokens.tag(self.tok) != .string_literal) {
            return self.fail("expected string literal runtime path as the first argument");
        }
        const raw = self.tokens.slice(self.tok);
        const runtime_path = raw[1 .. raw.len - 1];
        self.advance();

        var is_main = false;
        var extends_alias: ?[]const u8 = null;
        var extends_span: ast.Span = .{ .start = 0, .end = 0 };
        var implements_aliases = std.ArrayList([]const u8).empty;
        var saw_implements = false;
        while (self.tokens.tag(self.tok) == .comma) {
            self.advance();
            if (self.tokens.tag(self.tok) == .r_paren) break;
            if (self.tokens.tag(self.tok) != .identifier) {
                return self.fail("expected named argument 'extends', 'implements', or 'main'");
            }
            const arg_name = self.tokens.slice(self.tok);
            self.advance();
            try self.expect(.equal);
            if (std.mem.eql(u8, arg_name, "main")) {
                if (self.tokens.tag(self.tok) == .kw_true) {
                    is_main = true;
                    self.advance();
                } else if (self.tokens.tag(self.tok) == .kw_false) {
                    is_main = false;
                    self.advance();
                } else {
                    return self.fail("expected true or false after 'main ='");
                }
            } else if (std.mem.eql(u8, arg_name, "extends")) {
                if (extends_alias != null) {
                    return self.fail("'extends' takes one type");
                }
                extends_span = .{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
                extends_alias = try self.parseRuntimeAlias();
            } else if (std.mem.eql(u8, arg_name, "implements")) {
                if (saw_implements) {
                    return self.fail("'implements' takes one '.[…]' list");
                }
                saw_implements = true;
                try self.parseRuntimeAliasPack(&implements_aliases);
            } else {
                return self.fail("expected named argument 'extends', 'implements', or 'main'");
            }
        }
        try self.expect(.r_paren);

        if (implements_aliases.items.len > 0 and (runtime == .jni_interface or runtime == .objc_protocol or runtime == .swift_protocol)) {
            return self.fail("'implements' is only legal on a class");
        }
        if (is_main and (runtime != .jni_class and runtime != .objc_class)) {
            return self.fail("'main = true' is only legal on @JniClass or @ObjcClass");
        }

        // `@extern()` / `@export()` after the constructor:
        //   `… @extern() { … }`  ⇒ reference an existing runtime class.
        //   `… @export() { … }`  ⇒ define + register a new sx class (the default).
        var is_extern_eff = false;
        if (self.tokens.tag(self.tok) == .at_extern or self.tokens.tag(self.tok) == .at_export) {
            is_extern_eff = (try self.parseLinkage(.none)).modifier == .extern_;
        }

        try self.expect(.l_brace);

        var members = std.ArrayList(ast.RuntimeClassMember).empty;
        if (extends_alias) |alias| {
            try members.append(self.allocator, .{ .extends = alias });
        }
        for (implements_aliases.items) |alias| {
            try members.append(self.allocator, .{ .implements = alias });
        }
        while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
            // Field: name: Type;       (instance field — JNI Get/Set<Type>Field)
            // Method: name :: (args...) -> Ret;
            if (self.tokens.tag(self.tok) == .kw_private) {
                return self.fail("'private' is not allowed on a runtime-class field");
            }
            if (self.tokens.tag(self.tok) != .identifier) {
                return self.fail("expected member name in a runtime-class body");
            }
            const member_name = self.tokens.slice(self.tok);
            self.advance();

            if (self.tokens.tag(self.tok) == .colon) {
                self.advance(); // consume `:`
                var field_type: *Node = undefined;
                var is_property = false;
                var property_modifiers: []const []const u8 = &.{};
                if (self.tokens.tag(self.tok) == .at_identifier and
                    std.mem.eql(u8, self.tokens.slice(self.tok), contracts.objc_property_head))
                {
                    const parsed = try self.parseObjcPropertyType();
                    field_type = parsed.payload;
                    is_property = true;
                    property_modifiers = parsed.modifiers;
                } else {
                    field_type = try self.parseTypeExpr();
                }

                try self.expect(.semicolon);
                try members.append(self.allocator, .{ .field = .{
                    .name = member_name,
                    .field_type = field_type,
                    .is_property = is_property,
                    .property_modifiers = property_modifiers,
                } });
                continue;
            }

            try self.expect(.colon_colon);

            // Class-level constant `name :: Type = expr;` inside
            // a `@ObjcClass` block. Reframed as a synthesized class method
            // with an expression body (`name :: () -> Type => expr;`) so
            // the class-synthesis pipeline picks it up:
            // a class-method IMP is emitted and registered on the metaclass.
            // Apple's runtime calls the IMP from `[Cls foo]` — there's no
            // runtime-level distinction between a class-level constant and
            // a niladic class method, just a difference in source spelling.
            if (self.tokens.tag(self.tok) != .l_paren) {
                const ret_type = try self.parseTypeExpr();
                try self.expect(.equal);
                const expr_node = try self.parseExpr();
                try self.expect(.semicolon);
                const stmts = try self.allocator.alloc(*Node, 1);
                stmts[0] = expr_node;
                const block_node = try self.createNode(expr_node.span.start, .{ .block = .{ .stmts = stmts, .produces_value = true } });
                try members.append(self.allocator, .{ .method = .{
                    .name = member_name,
                    .params = &.{},
                    .param_names = &.{},
                    .param_name_spans = &.{},
                    .return_type = ret_type,
                    .is_static = true,
                    .jni_descriptor_override = null,
                    .selector_override = null,
                    .body = block_node,
                } });
                continue;
            }

            try self.expect(.l_paren);

            var param_types = std.ArrayList(*Node).empty;
            var param_names = std.ArrayList([]const u8).empty;
            var param_name_spans = std.ArrayList(ast.Span).empty;
            var param_name_is_raw = std.ArrayList(bool).empty;
            while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
                if (param_types.items.len > 0) {
                    try self.expect(.comma);
                    if (self.tokens.tag(self.tok) == .r_paren) break;
                }
                if (self.tokens.tag(self.tok) != .identifier and self.tokens.tag(self.tok) != .kw_Self) {
                    return self.fail("expected parameter name in '@JniClass' method");
                }
                const pname = self.tokens.slice(self.tok);
                try param_name_spans.append(self.allocator, .{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) });
                try param_name_is_raw.append(self.allocator, self.tokens.flagsOf(self.tok).is_raw);
                self.advance();
                try self.expect(.colon);
                const ptype = try self.parseTypeExpr();
                try param_names.append(self.allocator, pname);
                try param_types.append(self.allocator, ptype);
            }
            try self.expect(.r_paren);

            // Instance vs class method is determined by the first param's
            // TYPE: `*Self` (pointer-to-Self) ⇒ instance method, anything
            // else (including a method with no params at all) ⇒ class
            // method. Keying on the type, not the param name, means the
            // user can call the receiver whatever they like — `this`,
            // `me`, etc. — without changing the dispatch shape.
            const is_static = blk: {
                if (param_types.items.len == 0) break :blk true;
                const first = param_types.items[0];
                if (first.data != .pointer_type_expr) break :blk true;
                const pointee = first.data.pointer_type_expr.pointee_type;
                if (pointee.data != .type_expr) break :blk true;
                break :blk !pointee.data.type_expr.namesSelf();
            };

            var return_type: ?*Node = null;
            if (self.tokens.tag(self.tok) == .arrow) {
                self.advance();
                return_type = try self.parseFnReturnType();
            }

            var jni_note: JniMethodNote = .{};
            var sel_override: ?[]const u8 = null;
            if (self.tokens.tag(self.tok) == .at_identifier) {
                const note = self.tokens.slice(self.tok);
                if (std.mem.eql(u8, note, contracts.objc_method_head)) {
                    sel_override = try self.parseObjcMethodNote();
                } else if (std.mem.eql(u8, note, contracts.jni_method_head)) {
                    jni_note = try self.parseJniMethodNote();
                }
            }

            switch (self.tokens.tag(self.tok)) {
                .at_cpu_enable, .at_cpu_require, .at_intrinsic => return self.fail("'@cpu.enable' and '@intrinsic' are not allowed on a method of an '@ObjcClass' or a '@JniClass': the runtime calls it, and no SX caller proves the features"),
                else => {},
            }

            // Method body is optional: `;` → declaration (extern or inherited
            // method we just want to call); `{ ... }` → sx-side block body
            // for sx-defined classes; `=> expr;` → expression-body form
            // Lowered as a single-statement block holding `expr`.
            var body_node: ?*Node = null;
            if (self.tokens.tag(self.tok) == .l_brace) {
                body_node = try self.parseBlock();
            } else if (self.tokens.tag(self.tok) == .fat_arrow) {
                self.advance();
                const expr = try self.parseExpr();
                try self.expect(.semicolon);
                const stmts = try self.allocator.alloc(*Node, 1);
                stmts[0] = expr;
                body_node = try self.createNode(expr.span.start, .{ .block = .{ .stmts = stmts, .produces_value = true } });
            } else {
                try self.expect(.semicolon);
            }

            try members.append(self.allocator, .{ .method = .{
                .name = member_name,
                .params = try param_types.toOwnedSlice(self.allocator),
                .param_names = try param_names.toOwnedSlice(self.allocator),
                .param_name_spans = try param_name_spans.toOwnedSlice(self.allocator),
                .param_name_is_raw = try param_name_is_raw.toOwnedSlice(self.allocator),
                .return_type = return_type,
                .is_static = is_static,
                .jni_descriptor_override = jni_note.descriptor,
                .jni_annotation = jni_note.annotation,
                .selector_override = sel_override,
                .body = body_node,
            } });
        }
        try self.expect(.r_brace);

        return try self.createNode(start_pos, .{ .runtime_class_decl = .{
            .name = name,
            .runtime_path = runtime_path,
            .runtime = runtime,
            .members = try members.toOwnedSlice(self.allocator),
            .extends_span = extends_span,
            .is_extern = is_extern_eff,
            .is_main = is_main,
            .is_raw = name_is_raw,
        } });
    }

    fn parseImplBlock(self: *Parser, start_pos: u32) anyerror!*Node {
        self.advance(); // skip 'impl'

        // A function-type head — `impl (i64) -> i64 for Accumulator` — makes
        // the conformer callable and names no protocol.
        var protocol_fn_type: ?*Node = null;
        if (self.tokens.tag(self.tok) == .l_paren) {
            if (self.tagAfterParenGroup() != .arrow) return self.failFnBoundWithoutArrow();
            protocol_fn_type = try self.parseTypeExpr();
        }

        // Protocol name. A contract protocol (`impl @BuildSink(P) for …`) is an
        // ordinary protocol here — the `@` is part of its name.
        if (protocol_fn_type == null and self.tokens.tag(self.tok) != .identifier and self.tokens.tag(self.tok) != .at_identifier) {
            return self.fail("expected a constraint, interface, or function-type head after 'impl'");
        }
        const protocol_name = if (protocol_fn_type != null) "" else (try self.parseQualifiedName()).name;

        // Optional protocol type args: impl Into(Block) for ...
        var protocol_type_args = std.ArrayList(*Node).empty;
        if (protocol_fn_type == null and self.tokens.tag(self.tok) == .l_paren) {
            self.advance(); // skip '('
            while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
                if (protocol_type_args.items.len > 0) {
                    try self.expect(.comma);
                    if (self.tokens.tag(self.tok) == .r_paren) break;
                }
                try protocol_type_args.append(self.allocator, try self.parseTypeExpr());
            }
            try self.expect(.r_paren);
        }

        // 'for' — note: 'for' is a keyword (kw_for), not an identifier
        if (self.tokens.tag(self.tok) != .kw_for) {
            return self.fail("expected 'for' after the name in an impl block");
        }
        self.advance();

        // Nullary impl targets bind generic parameters; parameterized heads take a type expression.
        var target_type: []const u8 = "";
        var target_is_raw = false;
        var target_qualifier_is_raw: []const bool = &.{};
        var target_type_expr: ?*Node = null;
        var target_type_params = std.ArrayList(ast.StructTypeParam).empty;

        if (protocol_type_args.items.len > 0 or protocol_fn_type != null) {
            // Parameterised protocol or function-type head — source is a
            // general TypeExpr that mentions the arguments' binders bare
            // (`Buffer(T)` after `Series($T)`).
            var binder_names = std.ArrayList([]const u8).empty;
            try binder_names.appendSlice(self.allocator, self.struct_type_params);
            for (protocol_type_args.items) |arg| {
                if (arg.data == .type_expr and arg.data.type_expr.is_generic) try binder_names.append(self.allocator, arg.data.type_expr.name);
            }
            const saved_struct_type_params = self.struct_type_params;
            self.struct_type_params = binder_names.items;
            defer self.struct_type_params = saved_struct_type_params;
            target_type_expr = try self.parseTypeExpr();
            // Synthesize a string view of the source for name-only consumers
            // (LSP hover, etc.). The semantic key for the impl map uses
            // structural mangling, not this string.
            if (target_type_expr.?.data == .type_expr) {
                target_type = target_type_expr.?.data.type_expr.name;
                target_is_raw = target_type_expr.?.data.type_expr.is_raw;
                target_qualifier_is_raw = target_type_expr.?.data.type_expr.qualifier_is_raw;
            }
        } else {
            if (self.tokens.tag(self.tok) != .identifier and !self.tokens.tag(self.tok).isTypeKeyword()) {
                return self.fail("expected type name after 'for'");
            }
            const target = try self.parseQualifiedName();
            target_type = target.name;
            target_is_raw = target.is_raw;
            target_qualifier_is_raw = target.qualifier_is_raw;

            // Optional type params: impl Protocol for List($T)
            if (self.tokens.tag(self.tok) == .l_paren) {
                self.advance(); // skip '('
                while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
                    if (target_type_params.items.len > 0) {
                        try self.expect(.comma);
                        if (self.tokens.tag(self.tok) == .r_paren) break;
                    }
                    try self.expect(.dollar);
                    if (self.tokens.tag(self.tok) != .identifier) {
                        return self.fail("expected type parameter name after '$'");
                    }
                    const param_name = self.tokens.slice(self.tok);
                    self.advance();
                    // Optional constraint — always `Type`.
                    const constraint = try self.createNode(self.tokens.start(self.tok), .{ .type_expr = .{ .name = "Type" } });
                    try target_type_params.append(self.allocator, .{ .name = param_name, .constraint = constraint });
                }
                try self.expect(.r_paren);
            }
        }

        try self.expect(.l_brace);

        // Set struct type params context so method params can reference T without $
        var tp_names = std.ArrayList([]const u8).empty;
        for (target_type_params.items) |tp| try tp_names.append(self.allocator, tp.name);
        const saved_struct_type_params = self.struct_type_params;
        self.struct_type_params = tp_names.items;
        defer self.struct_type_params = saved_struct_type_params;

        var methods = std.ArrayList(*Node).empty;

        while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
            // Method: name :: (params) -> type { body }
            if (!self.isMemberDeclName()) {
                return self.failMemberDeclName("expected method name in impl block");
            }
            const method_start = self.tokens.start(self.tok);
            const method_name = self.tokens.slice(self.tok);
            const method_name_span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
            const method_is_raw = self.tokens.flagsOf(self.tok).is_raw;
            self.advance();
            try self.expect(.colon_colon);

            if (self.tokens.tag(self.tok) == .l_paren and self.isFunctionDef()) {
                try methods.append(self.allocator, try self.parseFnDecl(method_name, method_name_span, method_is_raw, method_start));
            } else {
                return self.fail("expected function declaration in impl block");
            }
        }

        try self.expect(.r_brace);

        return try self.createNode(start_pos, .{ .impl_block = .{
            .protocol_name = protocol_name,
            .target_type = target_type,
            .target_is_raw = target_is_raw,
            .target_qualifier_is_raw = target_qualifier_is_raw,
            .target_type_params = try target_type_params.toOwnedSlice(self.allocator),
            .methods = try methods.toOwnedSlice(self.allocator),
            .protocol_type_args = try protocol_type_args.toOwnedSlice(self.allocator),
            .target_type_expr = target_type_expr,
            .protocol_fn_type = protocol_fn_type,
        } });
    }

    fn parseStructLiteral(self: *Parser, struct_name: ?[]const u8, type_expr: ?*Node, start_pos: u32) anyerror!*Node {
        try self.expect(.l_brace);

        var field_inits = std.ArrayList(ast.StructFieldInit).empty;

        while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
            if (field_inits.items.len > 0) {
                try self.expect(.comma);
                if (self.tokens.tag(self.tok) == .r_brace) break;
            }

            // Spread element: `.{ ..xs }` / `.{ a, ..t, b }` — reuses
            // `spread_expr` as a positional init, mirroring `.( )`'s spread
            // (tuple/pack spreads route in lowering).
            if (self.tokens.tag(self.tok) == .dot_dot) {
                const sp_start = self.tokens.start(self.tok);
                self.advance(); // skip '..'
                const operand = try self.parseExpr();
                const spread = try self.createNode(sp_start, .{ .spread_expr = .{ .operand = operand } });
                try field_inits.append(self.allocator, .{ .name = null, .value = spread });
                continue;
            }

            // Named field: an IDENTIFIER followed by '='. A keyword label takes
            // the backtick raw escape (`` .{ `if = 2 } ``); bare, the keyword
            // heads a positional expression (`.{ if x then 1 else 2 }`).
            if (self.tokens.tag(self.tok) == .identifier) {
                const saved = self.tok;
                const fname = self.tokens.slice(self.tok);
                const ident_start = self.tokens.start(self.tok);
                const name_span = ast.Span{ .start = ident_start, .end = self.tokens.end(self.tok) };
                self.advance();

                if (self.tokens.tag(self.tok) == .equal) {
                    // Named field: name = expr
                    self.advance(); // skip '='
                    const value = try self.parseExpr();
                    try field_inits.append(self.allocator, .{ .name = fname, .name_span = name_span, .value = value });
                    continue;
                } else if (self.tokens.tag(self.tok) == .comma or self.tokens.tag(self.tok) == .r_brace) {
                    // Shorthand: just an identifier (name = identifier with same name)
                    const ident_node = try self.createNode(ident_start, .{ .identifier = .{ .name = fname } });
                    try field_inits.append(self.allocator, .{ .name = fname, .name_span = name_span, .value = ident_node, .was_shorthand = true });
                    continue;
                }

                // Not named — backtrack and parse as positional expression
                self.tok = saved;
            }

            // Positional field: just an expression
            const value = try self.parseExpr();
            try field_inits.append(self.allocator, .{ .name = null, .value = value });
        }
        try self.expect(.r_brace);

        return try self.createNode(start_pos, .{ .struct_literal = .{
            .struct_name = struct_name,
            .type_expr = type_expr,
            .field_inits = try field_inits.toOwnedSlice(self.allocator),
        } });
    }

    fn reconstructQualifiedName(self: *Parser, node: *Node) ![]const u8 {
        if (node.data == .identifier) return node.data.identifier.name;
        if (node.data == .field_access) {
            const obj_name = try self.reconstructQualifiedName(node.data.field_access.object);
            return std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ obj_name, node.data.field_access.field });
        }
        return error.ParseError;
    }

    /// A parsed parameter list: its fixed parameters, and whether it ends in a
    /// `...` C-variadic tail (which binds no name and no type, so it is a flag
    /// rather than a `Param`).
    const ParamList = struct {
        params: []const ast.Param,
        is_c_variadic: bool = false,
        /// Span of the `...`, for the refusals that name it.
        tail_span: ast.Span = .{ .start = 0, .end = 0 },
    };

    /// Parse a parenthesized parameter list: `(name: type, $T: Type, args: ..Any)`
    /// Handles `$` generic params, `..` variadic marker, and comptime detection.
    /// Expects opening `(` already NOT consumed — this function consumes `(` through `)`.
    fn parseParams(self: *Parser) anyerror!ParamList {
        try self.expect(.l_paren);
        return self.parseParamsUntil(.r_paren);
    }

    /// The parameter list itself, with its opener already consumed and `close`
    /// as its closer: `)` for a signature, `|` for a closure literal.
    fn parseParamsUntil(self: *Parser, close: Tag) anyerror!ParamList {
        const saved_alternatives = self.allow_bound_alternatives;
        defer self.allow_bound_alternatives = saved_alternatives;
        if (close == .pipe) self.allow_bound_alternatives = false;
        var params = std.ArrayList(ast.Param).empty;
        var is_c_variadic = false;
        var tail_span: ast.Span = .{ .start = 0, .end = 0 };
        while (self.tokens.tag(self.tok) != close and self.tokens.tag(self.tok) != .eof) {
            if (params.items.len > 0) {
                try self.expect(.comma);
                if (self.tokens.tag(self.tok) == close) break;
            }
            // The C-variadic tail is the last entry, so an ordinary trailing
            // comma may follow it and nothing else may.
            if (self.tokens.tag(self.tok) == .dot_dot_dot) {
                const dots = self.tokens.token(self.tok).loc;
                is_c_variadic = true;
                tail_span = .{ .start = dots.start, .end = dots.end };
                self.advance();
                if (self.tokens.tag(self.tok) == .comma) self.advance();
                if (self.tokens.tag(self.tok) != close) {
                    return self.failAt(tail_span, "a C-variadic '...' tail must be the last parameter entry");
                }
                break;
            }
            // Leading `..` marks a variadic param at the binding site:
            // `..$args` (heterogeneous comptime pack), `..$ts: []Type` (type
            // pack), `..$xs/P` (bounded pack), `..xs: []T` (slice).
            var is_variadic = false;
            if (self.tokens.tag(self.tok) == .dot_dot) {
                is_variadic = true;
                self.advance();
            }
            var is_ct_param = false;
            if (self.tokens.tag(self.tok) == .dollar) {
                is_ct_param = true;
                self.advance();
            }
            if (!self.isIdentLike()) {
                return self.fail("expected parameter name");
            }
            const param_name = self.tokens.slice(self.tok);
            const param_name_span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
            const param_is_raw = self.tokens.flagsOf(self.tok).is_raw;
            self.advance();
            if (is_variadic and is_ct_param and self.tokens.tag(self.tok) == .slash) {
                self.advance(); // consume '/'
                if (self.tokens.tag(self.tok) == .l_paren) {
                    return self.fail("a pack takes no function-type bound");
                }
                const bound = try self.parseBoundExpr();
                try params.append(self.allocator, .{ .name = param_name, .name_span = param_name_span, .type_expr = bound, .is_variadic = true, .is_pack = true, .is_raw = param_is_raw });
                continue;
            }
            const variadic_not_slice = "a variadic's type must be a slice";
            // Optional type annotation: if no ':', infer type from context
            if (self.tokens.tag(self.tok) != .colon) {
                // A variadic binding has no context to infer from: the slice
                // form is its annotation, and a pack's element types come from
                // the call.
                if (is_variadic and !is_ct_param) return self.failAt(param_name_span, variadic_not_slice);
                const inferred_node = try self.createNode(param_name_span.start, .{ .inferred_type = {} });
                try params.append(self.allocator, .{ .name = param_name, .name_span = param_name_span, .type_expr = inferred_node, .is_variadic = is_variadic, .is_comptime = is_ct_param, .is_raw = param_is_raw });
                continue;
            }
            self.advance(); // consume ':'
            const param_type = try self.parseTypeExpr();
            // A type name may resolve to a slice; lowering refuses one that does not.
            if (is_variadic and !is_ct_param) switch (param_type.data) {
                .slice_type_expr, .parameterized_type_expr => {},
                .type_expr => |te| if (te.is_generic) return self.failAt(param_type.span, variadic_not_slice),
                else => return self.failAt(param_type.span, variadic_not_slice),
            };
            if (is_variadic and is_ct_param and !isTypeSlice(param_type)) return self.failAt(param_type.span, "a pack's type must be '[]Type'");
            var is_comptime_param = false;
            if (is_ct_param and param_type.data == .type_expr) {
                if (param_type.data.type_expr.namesKind()) {
                    // Bounds on the explicit form: `$T: Type/Eq/Hashable`.
                    const pc = try self.parseBoundList();
                    param_type.data = .{ .type_expr = .{ .name = param_name, .is_generic = true, .binder = .kind, .protocol_constraints = pc } };
                } else {
                    is_comptime_param = true;
                }
            }
            // Optional default value: `param: T = expr`. Stored on the Param
            // node; lowering fills it in for callers that omit this positional arg.
            var default_expr: ?*Node = null;
            if (self.tokens.tag(self.tok) == .equal) {
                self.advance(); // consume '='
                const saved_in_default = self.in_param_default;
                self.in_param_default = true;
                defer self.in_param_default = saved_in_default;
                default_expr = try self.parseBinary(Prec.none, if (close == .pipe) PipeRole.closer else .bit_or);
            }
            try params.append(self.allocator, .{ .name = param_name, .name_span = param_name_span, .type_expr = param_type, .is_variadic = is_variadic, .is_comptime = is_comptime_param, .default_expr = default_expr, .is_raw = param_is_raw });
        }
        for (params.items, 0..) |param, i| {
            if (param.is_variadic and i != params.items.len - 1) {
                return self.fail("variadic parameter must be the last parameter");
            }
        }
        // One tail per signature: a named `..name: []T` and a `...` state two
        // different contracts over the same argument positions.
        if (is_c_variadic and params.items.len > 0 and params.items[params.items.len - 1].is_variadic) {
            return self.failAt(tail_span, "a signature has one variadic tail: '..name: []T' or '...'");
        }
        try self.expect(close);
        return .{
            .params = try params.toOwnedSlice(self.allocator),
            .is_c_variadic = is_c_variadic,
            .tail_span = tail_span,
        };
    }

    fn isTypeSlice(node: *const Node) bool {
        if (node.data != .slice_type_expr) return false;
        const slice = node.data.slice_type_expr;
        if (slice.sentinel != null or slice.element_type.data != .type_expr) return false;
        const elem = slice.element_type.data.type_expr;
        return !elem.is_generic and !elem.is_raw and std.mem.eql(u8, elem.name, "Type");
    }

    /// Recursively find all generic type names ($T) in a type expression tree.
    /// Every bound the `$name` binder carries inside `node`, searching each
    /// element position a type constructor can nest one in — `*$S/@BuildSink(P)`
    /// binds `S` under a pointer, and the bounds belong to `S`, not to the
    /// pointer around it. Appends, so one binder's bounds accumulate across
    /// every spelling of it.
    fn collectBinderBounds(self: *Parser, node: *const Node, name: []const u8, out: *std.ArrayList(*Node)) void {
        switch (node.data) {
            .type_expr => |te| {
                if (te.is_generic and std.mem.eql(u8, te.name, name))
                    out.appendSlice(self.allocator, te.protocol_constraints) catch {};
                for (te.protocol_constraints) |c| collectBinderBounds(self, c, name, out);
            },
            .pointer_type_expr => |p| collectBinderBounds(self, p.pointee_type, name, out),
            .many_pointer_type_expr => |m| collectBinderBounds(self, m.element_type, name, out),
            .slice_type_expr => |s| collectBinderBounds(self, s.element_type, name, out),
            .array_type_expr => |a| collectBinderBounds(self, a.element_type, name, out),
            .optional_type_expr => |o| collectBinderBounds(self, o.inner_type, name, out),
            .parameterized_type_expr => |p| for (p.args) |a| collectBinderBounds(self, a, name, out),
            .tuple_type_expr => |t| for (t.field_types) |f| collectBinderBounds(self, f, name, out),
            .closure_type_expr => |c| {
                for (c.param_types) |p| collectBinderBounds(self, p, name, out);
                if (c.return_type) |r| collectBinderBounds(self, r, name, out);
            },
            .function_type_expr => |f| {
                for (f.param_types) |p| collectBinderBounds(self, p, name, out);
                if (f.return_type) |r| collectBinderBounds(self, r, name, out);
            },
            .spread_expr => |s| collectBinderBounds(self, s.operand, name, out),
            else => {},
        }
    }

    fn collectGenericNames(
        node: *Node,
        list: *std.ArrayList([]const u8),
        allocator: std.mem.Allocator,
        variadic: *std.StringHashMap(void),
        in_spread: bool,
    ) void {
        switch (node.data) {
            .type_expr => |te| {
                if (te.is_generic) {
                    var already = false;
                    for (list.items) |n| {
                        if (std.mem.eql(u8, n, te.name)) {
                            already = true;
                            break;
                        }
                    }
                    if (!already and in_spread) variadic.put(te.name, {}) catch {};
                    list.append(allocator, te.name) catch {};
                }
                for (te.protocol_constraints) |c| collectGenericNames(c, list, allocator, variadic, false);
            },
            .pointer_type_expr => |pte| collectGenericNames(pte.pointee_type, list, allocator, variadic, false),
            .many_pointer_type_expr => |mpte| collectGenericNames(mpte.element_type, list, allocator, variadic, false),
            .slice_type_expr => |ste| collectGenericNames(ste.element_type, list, allocator, variadic, false),
            .array_type_expr => |ate| collectGenericNames(ate.element_type, list, allocator, variadic, false),
            .optional_type_expr => |ote| collectGenericNames(ote.inner_type, list, allocator, variadic, false),
            .parameterized_type_expr => |pte| {
                for (pte.args) |arg| collectGenericNames(arg, list, allocator, variadic, false);
            },
            .tuple_type_expr => |tte| {
                // A failable closure return `Closure() -> $R !E` folds to a
                // `(T, !)` tuple_type_expr (parseFnReturnType), so the `$R`
                // binding site lives inside the tuple's field_types — descend so
                // the value type's generic is still inferred from the call site.
                for (tte.field_types) |ft| collectGenericNames(ft, list, allocator, variadic, false);
            },
            .closure_type_expr => |cte| {
                for (cte.param_types) |pt| collectGenericNames(pt, list, allocator, variadic, false);
                if (cte.return_type) |rt| collectGenericNames(rt, list, allocator, variadic, false);
            },
            .function_type_expr => |fte| {
                for (fte.param_types) |pt| collectGenericNames(pt, list, allocator, variadic, false);
                if (fte.return_type) |rt| collectGenericNames(rt, list, allocator, variadic, false);
            },
            .spread_expr => |s| collectGenericNames(s.operand, list, allocator, variadic, true),
            .error_type_expr => |ete| if (ete.binder) {
                for (list.items) |n| if (std.mem.eql(u8, n, ete.operands[0])) return;
                list.append(allocator, ete.operands[0]) catch {};
            },
            .bound_alternatives => |ba| for (ba.alternatives) |alt| collectGenericNames(alt, list, allocator, variadic, false),
            else => {},
        }
    }

    /// Collect generic type params and comptime value params from parameter annotations.
    fn collectTypeParams(self: *Parser, params: []const ast.Param) ![]const ast.StructTypeParam {
        var type_params = std.ArrayList(ast.StructTypeParam).empty;
        var seen = std.StringHashMap(void).init(self.allocator);
        for (params) |param| {
            if (param.is_comptime) {
                if (!seen.contains(param.name)) {
                    try seen.put(param.name, {});
                    try type_params.append(self.allocator, .{ .name = param.name, .constraint = param.type_expr });
                }
            } else {
                // Collect all generic type params found anywhere in the type expression
                var generic_names = std.ArrayList([]const u8).empty;
                var variadic_names = std.StringHashMap(void).init(self.allocator);
                collectGenericNames(param.type_expr, &generic_names, self.allocator, &variadic_names, false);
                for (generic_names.items) |gen_name| {
                    if (!seen.contains(gen_name)) {
                        try seen.put(gen_name, {});
                        const type_constraint = self.createNode(param.type_expr.span.start, .{ .type_expr = .{ .name = "Type" } }) catch continue;
                        type_params.append(self.allocator, .{
                            .name = gen_name,
                            .constraint = type_constraint,
                            .is_variadic = variadic_names.contains(gen_name),
                        }) catch {};
                    }
                }
            }
        }
        // Bounds are gathered after the names, over EVERY parameter: one binder
        // may be spelled in several of them (`(a: $T/Ord, b: $T/Show)`), and each
        // spelling's bounds are the declaration's. Keeping only the first
        // spelling's would discard a written constraint.
        for (type_params.items) |*tp| {
            var bounds = std.ArrayList(*Node).empty;
            for (params) |param| {
                if (param.is_comptime) continue;
                collectBinderBounds(self, param.type_expr, tp.name, &bounds);
            }
            if (bounds.items.len > 0)
                tp.protocol_constraints = bounds.toOwnedSlice(self.allocator) catch tp.protocol_constraints;
        }
        return try type_params.toOwnedSlice(self.allocator);
    }

    /// `@NAME :: (params) [-> R] { body }` or, where the implementation is the
    /// compiler's, `@NAME :: (params) [-> R];`. A bodyless declaration takes
    /// the `.intrinsic_expr` body node, so every downstream consumer reads one
    /// shape. Either form carries no ABI, linkage or `ufcs` modifier. A getter
    /// with no parameter (`active :: () -> bool @get;`) is read without `()`.
    fn parseAtFnDecl(self: *Parser, name: []const u8, name_span: ast.Span, start_pos: u32, name_is_raw: bool) anyerror!*Node {
        const list = try self.parseParams();
        if (list.is_c_variadic) {
            return self.failAt(list.tail_span, "a C-variadic '...' tail requires '@abi(.c)', '@extern(…)', or '@export(…)'");
        }
        const params = list.params;

        var return_type: ?*Node = null;
        if (self.tokens.tag(self.tok) == .arrow) {
            self.advance();
            return_type = try self.parseFnReturnType();
        }

        var is_get = false;
        if (self.tokens.tag(self.tok) == .at_get) {
            if (params.len != 0) return self.fail("an '@get' compiler-owned function takes no parameter");
            if (return_type == null) return self.fail("an '@get' compiler-owned function returns a value: add '-> T'");
            is_get = true;
            self.advance();
        }

        const body = if (self.tokens.tag(self.tok) == .l_brace)
            try self.parseBlock()
        else blk: {
            const body_start = self.tokens.start(self.tok);
            try self.expectStatementEnd();
            break :blk try self.createNode(body_start, .{ .intrinsic_expr = {} });
        };
        const type_params = try self.collectTypeParams(params);

        return try self.createNode(start_pos, .{ .fn_decl = .{
            .name = name,
            .params = params,
            .return_type = return_type,
            .body = body,
            .type_params = type_params,
            .name_span = name_span,
            .is_raw = name_is_raw,
            .is_get = is_get,
        } });
    }

    fn parseFnDecl(self: *Parser, name: []const u8, name_span: ast.Span, name_is_raw: bool, start_pos: u32) anyerror!*Node {
        const param_list = try self.parseParams();
        const params = param_list.params;

        // Optional return type
        var return_type: ?*Node = null;
        if (self.tokens.tag(self.tok) == .arrow) {
            self.advance();
            return_type = try self.parseFnReturnType();
        }

        // Optional `@get` / `@set` property-accessor marker:
        //   read:  `name :: (self) -> R @get => expr;`   (invoked via `obj.name`)
        //   write: `name :: (self, value: V) @set { … }` (invoked via `obj.name = rhs`)
        // The two share the marker slot; a `@set` has no return type (void) and
        // takes the receiver plus exactly one value parameter.
        var is_get = false;
        var is_set = false;
        if (self.tokens.tag(self.tok) == .at_get) {
            is_get = true;
            self.advance();
        } else if (self.tokens.tag(self.tok) == .at_set) {
            is_set = true;
            self.advance();
            if (return_type != null)
                return self.fail("a '@set' accessor returns void — drop the '-> T' return type");
            // self + exactly one value parameter. `params` here are the value/
            // receiver params only (type params `$T` are collected separately).
            if (params.len != 2)
                return self.fail("a '@set' accessor takes exactly the receiver and one value parameter");
        }

        const ann = try self.parseFnAnnotations();
        const abi = ann.abi orelse .default;
        const linkage: Linkage = ann.linkage orelse .{ .modifier = .none };
        const extern_export = linkage.modifier;
        if (ann.llvm_intrinsic != null and (abi != .default or extern_export != .none or is_get or is_set))
            return self.failAt(ann.llvm_intrinsic_span, "an '@intrinsic' declaration takes no ABI, linkage or accessor modifier");
        if ((ann.llvm_intrinsic != null or extern_export == .extern_) and (ann.storage.alignment != null or ann.storage.section != null))
            return self.fail("'@align' and '@section' place a function body: an '@extern' or '@intrinsic' declaration has none");

        // A `...` tail is legal only on an EFFECTIVE-C SIGNATURE: a
        // definition carrying `@abi(.c)` or `@export(…)`, or an `@extern(…)`
        // declaration. Every one of those emits the C shape with no implicit
        // sx context.
        if (param_list.is_c_variadic) {
            if (abi == .naked or abi == .win64) {
                return self.failAt(param_list.tail_span, if (abi == .naked)
                    "a C-variadic '...' tail cannot use explicit ABI '.naked'; use '@abi(.c)' or omit it on an '@extern(…)' or '@export(…)'"
                else
                    "a C-variadic '...' tail cannot use explicit ABI '.win64'; use '@abi(.c)' or omit it on an '@extern(…)' or '@export(…)'");
            }
            if (abi != .c and extern_export == .none) {
                return self.failAt(param_list.tail_span, "a C-variadic '...' tail requires '@abi(.c)', '@extern(…)', or '@export(…)'");
            }
        }

        // Body: block `{ ... }`, arrow `=> expr;`, or #compiler marker.
        // An `@extern` import has NO body — just `;`. The extern_export modifier
        // carries the linkage; we synthesize an empty block as the (non-optional)
        // body placeholder, and lowering routes on the modifier rather than this
        // block (no `*_expr` node — naming-constraint rule). `@export` keeps its
        // `{ … }` body and flows through the normal chain below.
        var is_arrow = false;
        const body = if (ann.llvm_intrinsic != null) blk: {
            if (self.tokens.tag(self.tok) != .semicolon)
                return self.fail("an '@intrinsic' declaration has no body: the LLVM intrinsic is its implementation");
            const semi_start = self.tokens.start(self.tok);
            try self.expectStatementEnd();
            const stmts = try self.allocator.alloc(*Node, 0);
            break :blk try self.createNode(semi_start, .{ .block = .{ .stmts = stmts, .produces_value = false } });
        } else if (extern_export == .extern_) blk: {
            const semi_start = self.tokens.start(self.tok);
            try self.expectStatementEnd();
            const stmts = try self.allocator.alloc(*Node, 0);
            break :blk try self.createNode(semi_start, .{ .block = .{ .stmts = stmts, .produces_value = false } });
        } else if (self.tokens.tag(self.tok) == .fat_arrow) blk: {
            is_arrow = true;
            self.advance();
            const expr = try self.parseExpr();
            try self.expectStatementEnd();
            const stmts = try self.allocator.alloc(*Node, 1);
            stmts[0] = expr;
            const block_start = expr.span.start;
            const block = try self.createNode(block_start, .{ .block = .{ .stmts = stmts, .produces_value = true } });
            break :blk block;
        } else try self.parseBlock();

        const type_params = try self.collectTypeParams(params);

        return try self.createNode(start_pos, .{ .fn_decl = .{
            .name = name,
            .params = params,
            .return_type = return_type,
            .body = body,
            .type_params = type_params,
            .is_arrow = is_arrow,
            .abi = abi,
            .extern_export = extern_export,
            .extern_lib = linkage.lib,
            .extern_name = linkage.name,
            .name_span = name_span,
            .is_raw = name_is_raw,
            .is_get = is_get,
            .is_set = is_set,
            .is_c_variadic = param_list.is_c_variadic,
            .llvm_intrinsic = ann.llvm_intrinsic,
            .llvm_intrinsic_span = ann.llvm_intrinsic_span,
            .cpu_require = ann.require,
            .cpu_enable = ann.enable,
            .storage = ann.storage,
        } });
    }

    const FnAnnotations = struct {
        abi: ?ast.ABI = null,
        linkage: ?Linkage = null,
        llvm_intrinsic: ?[]const u8 = null,
        llvm_intrinsic_span: ast.Span = .{ .start = 0, .end = 0 },
        require: ?ast.CpuFeatureSet = null,
        enable: ?ast.CpuFeatureSet = null,
        storage: ast.StorageAttrs = .{},
    };

    /// The `@abi(…)`, `@align(N)`, `@section("…")`, `@extern(…)` or
    /// `@export(…)`, `@intrinsic("llvm.…")`, `@cpu.require(…)` and
    /// `@cpu.enable(…)` annotations after a function's return type, in any
    /// order, each at most once.
    fn parseFnAnnotations(self: *Parser) anyerror!FnAnnotations {
        var out: FnAnnotations = .{};
        while (true) {
            const ann_start = self.tokens.start(self.tok);
            switch (self.tokens.tag(self.tok)) {
                .at_abi => {
                    if (out.abi != null) return self.fail("a function takes one '@abi(…)'");
                    out.abi = try self.parseOptionalAbi();
                },
                .at_align, .at_section => try self.parseStorageAttr(&out.storage, "a function"),
                .at_extern, .at_export => {
                    if (out.linkage) |prior| {
                        const is_extern = self.tokens.tag(self.tok) == .at_extern;
                        if (is_extern != (prior.modifier == .extern_))
                            return self.fail("conflicting linkage: '@extern' and '@export' cannot be combined — a declaration is either an import ('@extern') or a definition ('@export')");
                        return self.fail(if (is_extern) "a function takes one '@extern(…)'" else "a function takes one '@export(…)'");
                    }
                    out.linkage = try self.parseLinkage(.lib_and_symbol);
                },
                .at_intrinsic => {
                    if (out.llvm_intrinsic != null) return self.fail("a function takes one '@intrinsic'");
                    self.advance();
                    try self.expect(.l_paren);
                    if (self.tokens.tag(self.tok) != .string_literal)
                        return self.fail("'@intrinsic' takes the LLVM intrinsic name as a string literal: '@intrinsic(\"llvm.x86.pclmulqdq\")'");
                    const raw = self.tokens.slice(self.tok);
                    const name = raw[1 .. raw.len - 1];
                    if (!std.mem.startsWith(u8, name, "llvm.")) return self.fail("an '@intrinsic' name starts with 'llvm.'");
                    self.advance();
                    try self.expect(.r_paren);
                    out.llvm_intrinsic = name;
                    out.llvm_intrinsic_span = .{ .start = ann_start, .end = self.tokens.start(self.tok) };
                },
                .at_cpu_require => {
                    if (out.require != null) return self.fail("a function takes one '@cpu.require'");
                    self.advance();
                    out.require = try self.parseCpuFeatureSet(ann_start, "@cpu.require");
                },
                .at_cpu_enable => {
                    if (out.enable != null) return self.fail("a function takes one '@cpu.enable'");
                    self.advance();
                    out.enable = try self.parseCpuFeatureSet(ann_start, "@cpu.enable");
                },
                else => break,
            }
        }
        if (out.require != null and out.llvm_intrinsic == null)
            return self.failAt(out.require.?.span, "'@cpu.require' states what an '@intrinsic' needs; a function with a body takes '@cpu.enable'");
        if (out.enable != null and out.llvm_intrinsic != null)
            return self.failAt(out.enable.?.span, "an '@intrinsic' takes '@cpu.require', not '@cpu.enable'");
        return out;
    }

    /// `(.arch.feature, …)` after `head`: one or more features of one
    /// architecture, each once, each a feature of `cpu_features`.
    fn parseCpuFeatureSet(self: *Parser, start: u32, comptime head: []const u8) anyerror!ast.CpuFeatureSet {
        try self.expect(.l_paren);
        var list = std.ArrayList(u16).empty;
        var arch: ?cpu_features.Arch = null;
        while (self.tokens.tag(self.tok) != .r_paren) {
            const feat_start = self.tokens.start(self.tok);
            if (self.tokens.tag(self.tok) != .dot)
                return self.fail("'" ++ head ++ "' takes features written '.arch.feature', such as '.x86.pclmul'");
            self.advance();
            if (self.tokens.tag(self.tok) != .identifier or self.tokens.flagsOf(self.tok).is_raw)
                return self.fail("'" ++ head ++ "' names an architecture: 'x86', 'aarch64' or 'wasm'");
            const arch_name = self.tokens.slice(self.tok);
            const this_arch = std.meta.stringToEnum(cpu_features.Arch, arch_name) orelse
                return self.failFmt("'{s}' is not an architecture of '" ++ head ++ "': write 'x86', 'aarch64' or 'wasm'", .{arch_name});
            self.advance();
            try self.expect(.dot);
            if (self.tokens.tag(self.tok) != .identifier or self.tokens.flagsOf(self.tok).is_raw)
                return self.fail("'" ++ head ++ "' names a feature as a plain identifier");
            const feat_name = self.tokens.slice(self.tok);
            const index = cpuFeatureIndex(this_arch, feat_name) orelse
                return self.failFmt("'{s}' is not a CPU feature of '{s}'", .{ feat_name, arch_name });
            if (arch) |a| if (a != this_arch)
                return self.failAt(ast.Span{ .start = feat_start, .end = self.tokens.end(self.tok) }, "one '" ++ head ++ "' names the features of one architecture");
            arch = this_arch;
            for (list.items) |seen| if (seen == index)
                return self.failFmt("'.{s}.{s}' is named twice", .{ arch_name, feat_name });
            try list.append(self.allocator, index);
            self.advance();
            if (self.tokens.tag(self.tok) == .comma) {
                self.advance();
                continue;
            }
            if (self.tokens.tag(self.tok) != .r_paren) return self.fail("expected ',' or ')'");
        }
        if (list.items.len == 0) return self.fail("'" ++ head ++ "' names at least one feature");
        try self.expect(.r_paren);
        return .{ .features = list.items, .span = .{ .start = start, .end = self.tokens.start(self.tok) } };
    }

    fn cpuFeatureIndex(arch: cpu_features.Arch, name: []const u8) ?u16 {
        for (cpu_features.features, 0..) |f, i| {
            if (f.arch == arch and std.mem.eql(u8, f.sx_name, name)) return @intCast(i);
        }
        return null;
    }

    fn parseBlock(self: *Parser) anyerror!*Node {
        return self.parseBlockAt(.local);
    }

    fn parseBlockAt(self: *Parser, placement: Placement) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        try self.expect(.l_brace);
        return self.parseBraceBody(start, false, placement);
    }

    /// The statements of a block whose `{` — at `start` — is already consumed.
    fn parseBlockBody(self: *Parser, start: u32) anyerror!*Node {
        return self.parseBraceBody(start, false, .local);
    }

    /// The items of a brace group whose `{` — at `start` — is already consumed.
    /// `commas` marks a juxtaposition's group, where `,` ends an item too.
    fn parseBraceBody(self: *Parser, start: u32, commas: bool, placement: Placement) anyerror!*Node {
        const saved_commas = self.comma_separates_items;
        self.comma_separates_items = commas;
        defer self.comma_separates_items = saved_commas;
        // This body's statements are classified here and nowhere else: the
        // enclosing statement's mark comes back untouched at the `}`.
        const saved_produces = self.last_stmt_produces_value;
        defer self.last_stmt_produces_value = saved_produces;
        var stmts = std.ArrayList(*Node).empty;
        var produces_value = false;
        while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
            const stmt = if (commas) try self.parseBraceItem() else try self.parseStmtAt(placement);
            try stmts.append(self.allocator, stmt);
            // The block's value-ness is its LAST statement's value-ness.
            produces_value = self.last_stmt_produces_value;
        }
        try self.expect(.r_brace);
        return try self.createNode(start, .{ .block = .{ .stmts = try stmts.toOwnedSlice(self.allocator), .produces_value = produces_value } });
    }

    /// One item of a juxtaposition's brace group. `name = value` binds here so
    /// that it ends on the group's separators. The label is an IDENTIFIER: a
    /// keyword one takes the backtick raw escape (`` Pair(i64){ `push = 7 } ``),
    /// bare it heads a statement.
    fn parseBraceItem(self: *Parser) anyerror!*Node {
        if (self.tokens.tag(self.tok) == .dot_dot) {
            const start = self.tokens.start(self.tok);
            self.advance();
            const operand = try self.parseExpr();
            const item = try self.createNode(start, .{ .spread_expr = .{ .operand = operand } });
            try self.expectSemicolonAfter(item);
            return item;
        }
        if (self.tokens.tag(self.tok) == .identifier and self.peekNext() == .equal) {
            const start = self.tokens.start(self.tok);
            const name = self.tokens.slice(self.tok);
            const target = try self.createNode(start, .{ .identifier = .{ .name = name, .is_raw = self.tokens.flagsOf(self.tok).is_raw } });
            self.advance(); // name
            self.advance(); // '='
            const value = try self.parseExpr();
            const item = try self.createNode(start, .{ .assignment = .{ .target = target, .op = .assign, .value = value } });
            try self.expectSemicolonAfter(item);
            return item;
        }
        return self.parseStmt();
    }

    /// `expr { … }` with the `{` at the cursor: the block's optional `|params|`
    /// header, then its items. The group is a function boundary — settling may
    /// yet make it a closure body.
    fn parseJuxtaposition(self: *Parser, head: *Node) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        try self.expect(.l_brace);
        var params: []const ast.Param = &.{};
        var env: ?[]const ast.EnvField = null;
        var has_header = false;
        if (self.tokens.tag(self.tok) == .pipe) {
            has_header = true;
            self.advance();
            const param_list = try self.parseParamsUntil(.pipe);
            if (param_list.is_c_variadic) {
                return self.failAt(param_list.tail_span, "C-variadic function pointers use '(fixed, ...) -> R @abi(.c)'; Closure values carry an sx environment");
            }
            params = param_list.params;
            env = try self.parseEnv();
        }
        const block = blk: {
            const boundary = self.beginFunctionBoundary();
            defer self.endFunctionBoundary(boundary);
            break :blk try self.parseBraceBody(start, true, .local);
        };
        const node = try self.createNode(head.span.start, .{ .juxtaposition = .{
            .expr = head,
            .block = block,
            .params = params,
            .env = env orelse &.{},
            .has_env = env != null,
            .type_params = try self.collectTypeParams(params),
            .has_header = has_header,
        } });
        node.span.end = block.span.end;
        return node;
    }

    /// Whether the `{` at the cursor attaches to `expr`. A head that owns its
    /// own brace group never juxtaposes, and a juxtaposition does not stack.
    fn juxtaposes(self: *Parser, expr: *const Node) bool {
        switch (expr.data) {
            .if_expr, .match_expr, .while_expr, .for_expr, .block, .juxtaposition, .struct_literal, .self_block => return false,
            else => {},
        }
        // A header reserves the brace group written at its own depth for the
        // statement body, so a juxtaposition that ends one is parenthesized:
        // `if (Button {}) { … }`.
        const h = self.headerAtCursor() orelse return true;
        if (h.kind != .push_context) return false;
        // `push` takes its body from the LAST group, so brace shape splits
        // `push Context { a = x } { body }` from `push ctx { body }`.
        if (!self.braceLooksLikeAggregateBody()) return false;
        return !(self.braceIsEmpty() and expr.data == .field_access);
    }

    /// The header whose reservation covers the token at the cursor: null once
    /// the cursor sits inside a group opened after the header began.
    fn headerAtCursor(self: *const Parser) ?Header {
        const h = self.header orelse return null;
        return if (self.tokens.depth(self.tok) == h.depth) h else null;
    }

    /// Consume the terminator after an expression: the written `;`, or one of
    /// the positions that ends the expression on its own — before the `}` that
    /// closes the enclosing block, or at the end of the file. A block-form
    /// expression ends at its own `}` and never takes one.
    fn expectSemicolonAfter(self: *Parser, expr: *Node) anyerror!void {
        const block_form = switch (expr.data) {
            .if_expr => |ie| !ie.is_inline,
            .match_expr, .while_expr, .for_expr, .block, .jni_env_block => true,
            else => false,
        };
        if (self.tokens.tag(self.tok) == .semicolon) {
            self.advance();
            return;
        }
        // Inside a juxtaposition's brace group, `,` separates items — the group
        // is an aggregate body or a statement list, and only types tell which.
        if (self.comma_separates_items and self.tokens.tag(self.tok) == .comma) {
            self.advance();
            return;
        }
        if (block_form or self.tokens.tag(self.tok) == .r_brace or self.tokens.tag(self.tok) == .eof) return;
        try self.expect(.semicolon); // emits "expected ;"
    }

    /// End an EXPRESSION statement: consume its terminator and mark the
    /// statement as carrying a value, which the enclosing block hands to
    /// whatever position demands one — `;` separates statements and decides
    /// nothing about the value.
    fn endExprStatement(self: *Parser, expr: *Node) anyerror!void {
        try self.expectSemicolonAfter(expr);
        self.last_stmt_produces_value = true;
    }

    /// End a DECLARATION at its initializer's terminator. A declaration is
    /// never its block's value, so this also clears the mark a block inside
    /// that initializer left behind.
    fn endDeclaration(self: *Parser, value: *Node) anyerror!void {
        try self.expectSemicolonAfter(value);
        self.last_stmt_produces_value = false;
    }

    /// End a statement that is a JUMP: it produces no value, so it is never
    /// its block's value. Its span takes the terminator in.
    fn endJumpStatement(self: *Parser, jump: *Node) anyerror!void {
        try self.expectSemicolonAfter(jump);
        jump.span.end = self.tokens.end(self.tokens.prev(self.tok));
        self.last_stmt_produces_value = false;
    }

    fn isJump(expr: *const Node) bool {
        return switch (expr.data) {
            .return_expr, .raise_expr, .break_expr, .continue_expr => true,
            else => false,
        };
    }

    /// A module-placement item has the file top level's grammar.
    fn parseStmtAt(self: *Parser, placement: Placement) anyerror!*Node {
        return switch (placement) {
            .module => self.parseTopLevel(),
            .local => self.parseStmt(),
        };
    }

    pub fn parseStmt(self: *Parser) anyerror!*Node {
        // Default: a statement carries no value unless `endExprStatement`
        // marks it an expression statement. Declarations, jumps and `defer`
        // never set it, so they leave the enclosing block value-less.
        self.last_stmt_produces_value = false;
        if (self.tokens.tag(self.tok) == .pipe) {
            return self.fail("a closure literal cannot open a statement — bind it (`f := |x| …`) or pass it as an argument");
        }
        // `@error("msg");` — compile-time diagnostic (fires when reached in live code).
        if (self.isErrorContractCall()) {
            return self.parseErrorDirective();
        }
        // `@context.extend` is a top-level-only directive: the Context is
        // assembled once per program, so a function-local declaration is
        // meaningless — reject it here with a placement error rather than
        // letting it fall through to a generic expression-parse failure.
        if (self.tokens.tag(self.tok) == .at_context_extend) {
            return self.fail("'@context.extend' is only allowed at top level (module scope)");
        }
        if (self.tokens.tag(self.tok) == .kw_private) {
            return self.fail("'private' is only allowed on module-scope declarations");
        }
        if (self.tokens.tag(self.tok) == .dot_dot) {
            return self.fail("a scope spread is only allowed at file top level or inside another scope");
        }
        // Check if this is a declaration (IDENT followed by ::, :=, or : type)
        if (self.isIdentLike()) {
            const saved = self.tok;
            const start = self.tokens.start(self.tok);
            const name = self.tokens.slice(self.tok);
            const name_span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
            const name_is_raw = self.tokens.flagsOf(self.tok).is_raw;
            self.advance();

            if (self.tokens.tag(self.tok) == .colon_colon) {
                self.advance();
                return self.parseConstBinding(name, name_span, start, name_is_raw, .local);
            }
            if (self.tokens.tag(self.tok) == .colon_equal) {
                self.advance();
                const value = try self.parseExpr();
                try self.endDeclaration(value);
                return try self.createNode(start, .{ .var_decl = .{ .name = name, .name_span = name_span, .type_annotation = null, .value = value, .is_raw = name_is_raw } });
            }
            if (self.tokens.tag(self.tok) == .colon) {
                self.advance();
                return self.parseTypedBinding(name, name_span, start, name_is_raw);
            }

            // Multi-target assignment: ident, expr, ... = expr, expr, ...;
            if (self.tokens.tag(self.tok) == .comma and !self.comma_separates_items) {
                const first_target = try self.createNode(start, .{ .identifier = .{ .name = name, .is_raw = name_is_raw } });
                return try self.parseMultiAssign(first_target, start);
            }

            // Check for assignment operators
            if (assignmentInfo(self.tokens.tag(self.tok))) |op| {
                self.advance();
                const value = try self.parseExpr();
                try self.expectStatementEnd();
                const target = try self.createNode(start, .{ .identifier = .{ .name = name, .is_raw = name_is_raw } });
                return try self.createNode(start, .{ .assignment = .{ .target = target, .op = op, .value = value } });
            }

            // Not a declaration or assignment — backtrack and parse as expression
            self.tok = saved;
        }

        if (self.tokens.tag(self.tok) == .kw_return) {
            const jump = try self.parseReturn(.bit_or, .list);
            try self.endJumpStatement(jump);
            // The tuple a list spells starts where its `return` does, and
            // ends with it.
            if (jump.data.return_expr.value) |value| {
                if (value.span.start == jump.span.start) value.span.end = jump.span.end;
            }
            return jump;
        }

        // Defer statement: defer { body } | defer <expr>;
        // A braced body parses as a full statement block, so it supports every
        // statement form (destructure, `catch`-statement, …); the bare-expression
        // form keeps its trailing `;`.
        if (self.tokens.tag(self.tok) == .kw_defer) {
            const start = self.tokens.start(self.tok);
            self.advance();
            const saved_defer = self.in_defer_body;
            self.in_defer_body = true;
            defer self.in_defer_body = saved_defer;
            const deferred: *Node = if (self.tokens.tag(self.tok) == .l_brace)
                try self.parseBlock()
            else blk: {
                const e = try self.parseExpr();
                try self.expectStatementEnd();
                break :blk e;
            };
            return try self.createNode(start, .{ .defer_stmt = .{ .expr = deferred } });
        }

        // Insert directive: @insert <expr>;
        if (self.tokens.tag(self.tok) == .at_insert) {
            const start = self.tokens.start(self.tok);
            self.advance();
            const inner = try self.parseExpr();
            try self.expectStatementEnd();
            return try self.createNode(start, .{ .insert_expr = .{ .expr = inner } });
        }

        if (self.tokens.tag(self.tok) == .at_import) {
            return self.fail("'@import' is only allowed at top level (module scope)");
        }
        if (self.tokens.tag(self.tok) == .at_framework) {
            return self.fail("'@framework' is only allowed at top level (module scope)");
        }

        // inline if / inline match — compile-time conditionals
        if (self.tokens.tag(self.tok) == .kw_inline) {
            if (self.peekNext() == .kw_if) {
                self.advance(); // skip 'inline'
                const expr = try self.parseIfExpr(.bit_or, .local);
                markComptimeIfChain(expr);
                try self.endExprStatement(expr);
                return expr;
            }
            if (self.peekNext() == .kw_match) {
                self.advance(); // skip 'inline'
                const expr = try self.parseMatchExpr(.local);
                expr.data.match_expr.is_comptime = true;
                try self.endExprStatement(expr);
                return expr;
            }
            if (self.peekNext() == .kw_for) {
                self.advance(); // skip 'inline'
                const expr = try self.parseForExpr(.local);
                expr.data.for_expr.is_inline = true;
                try self.endExprStatement(expr);
                return expr;
            }
        }

        // Block-form if/while/for as statements — parse directly to prevent
        // postfix chaining (e.g. `if cond { ... }.field` being misparsed)
        if (self.tokens.tag(self.tok) == .kw_if) {
            const expr = try self.parseIfExpr(.bit_or, .local);
            try self.endExprStatement(expr);
            return expr;
        }
        if (self.tokens.tag(self.tok) == .kw_match) {
            const expr = try self.parseMatchExpr(.local);
            try self.endExprStatement(expr);
            return expr;
        }
        if (self.tokens.tag(self.tok) == .kw_while) {
            const expr = try self.parsePrimary(.bit_or);
            try self.endExprStatement(expr);
            return expr;
        }
        if (self.tokens.tag(self.tok) == .kw_for) {
            const expr = try self.parsePrimary(.bit_or);
            try self.endExprStatement(expr);
            return expr;
        }
        if (self.tokens.tag(self.tok) == .kw_push) {
            return try self.parsePushStmt();
        }

        // A bare scope block is a statement like the keyword-led forms above:
        // it ends at its `}` and never continues into a postfix chain, so
        // `{ … }` then `.flush()` on the next line is two statements. An
        // EXPRESSION that happens to end in a block — a trailing-block call, an
        // aggregate literal — is a different thing and keeps chaining.
        if (self.tokens.tag(self.tok) == .l_brace) {
            const block = try self.parseBlock();
            try self.endExprStatement(block);
            return block;
        }

        // Expression statement
        const expr = try self.parseExpr();

        // Multi-target assignment: expr, expr, ... = expr, expr, ...;
        if (self.tokens.tag(self.tok) == .comma and !self.comma_separates_items) {
            return try self.parseMultiAssign(expr, expr.span.start);
        }

        // Check for field assignment: expr = value; (e.g. a.b = 1;)
        if (assignmentInfo(self.tokens.tag(self.tok))) |op| {
            self.advance();
            const value = try self.parseExpr();
            try self.expectStatementEnd();
            return try self.createNode(expr.span.start, .{ .assignment = .{ .target = expr, .op = op, .value = value } });
        }

        if (isJump(expr)) {
            try self.endJumpStatement(expr);
            return expr;
        }

        // Block-form if/match/while/bare blocks don't require trailing semicolon
        try self.endExprStatement(expr);
        return expr;
    }

    // ---- Expression parsing (Pratt / precedence climbing) ----

    /// What a `|` after a completed operand means on this expression spine:
    /// the bitwise-OR infix, or the closer of the `|params|` list whose
    /// default this expression is. `.closer` reaches the default's own Pratt
    /// spine and the last unbracketed child of the productions that carry it;
    /// every other expression starts at `.bit_or` through `parseExpr`.
    const PipeRole = enum { bit_or, closer };

    pub fn parseExpr(self: *Parser) anyerror!*Node {
        return self.parseBinary(Prec.none, .bit_or);
    }

    fn parseExprRole(self: *Parser, pipe: PipeRole) anyerror!*Node {
        return self.parseBinary(Prec.none, pipe);
    }

    fn parseBinary(self: *Parser, min_prec: u8, pipe: PipeRole) anyerror!*Node {
        const lhs = try self.parseUnary(pipe);
        return self.parseBinaryRhs(lhs, min_prec, pipe);
    }

    fn parseBinaryRhs(self: *Parser, initial_lhs: *Node, min_prec: u8, pipe: PipeRole) anyerror!*Node {
        var lhs = initial_lhs;

        while (true) {
            if (pipe == .closer and self.tokens.tag(self.tok) == .pipe) break;

            // `expr catch (|e|)? fallback`, right-associative: the fallback
            // takes a following `catch`, and an operator below the tier ends
            // it. A `|` after `catch` opens the binding, never a closure
            // literal.
            if (self.tokens.tag(self.tok) == .kw_catch and Prec.catch_op >= min_prec) {
                self.advance();
                var binding: ?[]const u8 = null;
                var binding_span: ?ast.Span = null;
                var binding_is_raw = false;
                if (self.tokens.tag(self.tok) == .pipe) {
                    const name = self.tokens.next(self.tok);
                    if (self.tokens.tag(name) != .identifier or self.tokens.tag(self.tokens.next(name)) != .pipe) {
                        return self.fail("after `catch`, `|e|` binds the error — a closure literal used as the fallback is parenthesized: `catch (|x| …)`");
                    }
                    binding = self.tokens.slice(name);
                    binding_span = .{ .start = self.tokens.start(name), .end = self.tokens.end(name) };
                    binding_is_raw = self.tokens.flagsOf(name).is_raw;
                    self.tok = self.tokens.next(self.tokens.next(name));
                }
                const body = try self.parseBinary(Prec.catch_op, pipe);
                lhs = try self.createNode(lhs.span.start, .{ .catch_expr = .{
                    .operand = lhs,
                    .binding = binding,
                    .binding_span = binding_span,
                    .binding_is_raw = binding_is_raw,
                    .body = body,
                } });
                continue;
            }

            // `expr ?? default`, right-associative.
            if (self.tokens.tag(self.tok) == .question_question and Prec.null_coalesce >= min_prec) {
                self.advance();
                const rhs = try self.parseBinary(Prec.null_coalesce, pipe);
                lhs = try self.createNode(lhs.span.start, .{ .null_coalesce = .{ .lhs = lhs, .rhs = rhs } });
                continue;
            }

            // `x as T` / `x as? T`: the `?` glued to `as` makes the checked
            // query; a spaced `?` opens an optional target (`x as ?u8`).
            if (self.tokens.tag(self.tok) == .kw_as and Prec.cast >= min_prec) {
                self.advance();
                var checked = false;
                if (self.tokens.tag(self.tok) == .question and self.tokens.flagsOf(self.tok).glued_left) {
                    checked = true;
                    self.advance();
                }
                const saved_bounds = self.allow_type_bounds;
                self.allow_type_bounds = false;
                defer self.allow_type_bounds = saved_bounds;
                const target = try self.parseTypeExpr();
                lhs = try self.createNode(lhs.span.start, .{ .cast_expr = .{ .operand = lhs, .type_expr = target, .is_checked = checked } });
                continue;
            }

            const info = binaryInfo(self.tokens.tag(self.tok)) orelse break;
            if (info.prec < min_prec) break;

            const op = info.op;
            var op_tok = self.tok;
            self.advance();

            const rhs = if (op == .is_op) blk: {
                const saved_bounds = self.allow_type_bounds;
                self.allow_type_bounds = false;
                defer self.allow_type_bounds = saved_bounds;
                const target = try self.parseIsTarget();
                try self.rejectTighterAfterIs(pipe);
                break :blk target;
            } else try self.parseBinary(info.prec + 1, pipe);

            // Comparisons at the tier chain into one ChainedComparison node.
            if (isComparisonOp(op) and self.atComparison()) {
                var operands = std.ArrayList(*Node).empty;
                var ops = std.ArrayList(ast.BinaryOp.Op).empty;
                try operands.append(self.allocator, lhs);
                try operands.append(self.allocator, rhs);
                try ops.append(self.allocator, op);

                while (self.atComparison()) {
                    const chain_info = binaryInfo(self.tokens.tag(self.tok)) orelse break;
                    op_tok = self.tok;
                    self.advance();
                    const chain_rhs = try self.parseBinary(info.prec + 1, pipe);
                    try operands.append(self.allocator, chain_rhs);
                    try ops.append(self.allocator, chain_info.op);
                }

                lhs = try self.createNode(lhs.span.start, .{ .chained_comparison = .{
                    .operands = try operands.toOwnedSlice(self.allocator),
                    .ops = try ops.toOwnedSlice(self.allocator),
                } });
            } else {
                lhs = try self.createNode(lhs.span.start, .{ .binary_op = .{ .op = op, .lhs = lhs, .rhs = rhs } });
            }

            // `is` and `in` share the comparison tier but chain with nothing:
            // the chain above took every comparison that chains.
            if (info.prec == Prec.comparison) {
                const next = binaryInfo(self.tokens.tag(self.tok));
                if (next != null and next.?.prec == Prec.comparison) {
                    const first = self.tokens.slice(op_tok);
                    const second = self.tokens.slice(self.tok);
                    return self.fail(try std.fmt.allocPrint(
                        self.allocator,
                        "`{s}` does not chain with `{s}` — put one comparison in parentheses: `(a {s} b) {s} c`",
                        .{ second, first, first, second },
                    ));
                }
            }
        }

        return lhs;
    }

    /// The right of `is` is a type, and a type is no operand of an operator
    /// that binds tighter than `is`. Such an operator needs the test in
    /// parentheses.
    fn rejectTighterAfterIs(self: *Parser, pipe: PipeRole) error{ ParseError, OutOfMemory }!void {
        const tag = self.tokens.tag(self.tok);
        if (tag == .pipe and pipe == .closer) return;
        const tighter = switch (tag) {
            .kw_catch, .question_question, .kw_as => true,
            else => if (binaryInfo(tag)) |next| next.prec > Prec.comparison else false,
        };
        if (!tighter) return;
        const op = self.tokens.slice(self.tok);
        return self.fail(try std.fmt.allocPrint(
            self.allocator,
            "`{s}` binds tighter than `is` — put the `is` test in parentheses: `(a is T) {s} b`",
            .{ op, op },
        ));
    }

    fn parseUnary(self: *Parser, pipe: PipeRole) anyerror!*Node {
        if (self.tokens.tag(self.tok) == .minus_minus) {
            const start = self.tokens.start(self.tok);
            self.advance();
            const operand = try self.parseUnary(pipe);
            return try self.createNode(start, .{ .unary_op = .{ .op = .pre_decrement, .operand = operand } });
        }
        if (self.tokens.tag(self.tok) == .minus) {
            const start = self.tokens.start(self.tok);
            self.advance();
            const operand = try self.parseUnary(pipe);
            return try self.createNode(start, .{ .unary_op = .{ .op = .negate, .operand = operand } });
        }
        if (self.tokens.tag(self.tok) == .bang) {
            const start = self.tokens.start(self.tok);
            self.advance();
            const operand = try self.parseUnary(pipe);
            return try self.createNode(start, .{ .unary_op = .{ .op = .not, .operand = operand } });
        }
        if (self.tokens.tag(self.tok) == .tilde) {
            const start = self.tokens.start(self.tok);
            self.advance();
            const operand = try self.parseUnary(pipe);
            return try self.createNode(start, .{ .unary_op = .{ .op = .bit_not, .operand = operand } });
        }
        if (self.tokens.tag(self.tok) == .kw_xx) {
            const start = self.tokens.start(self.tok);
            self.advance();
            const operand = try self.parseUnary(pipe);
            return try self.createNode(start, .{ .unary_op = .{ .op = .xx, .operand = operand } });
        }
        // Prefix `*` — address-of. One glyph, two sides of the same coin:
        // prefix `*` TAKES a pointer, postfix `.*` FOLLOWS one, and `*T` in
        // a type position is the pointer TYPE. On a Type-valued operand the
        // lowering resolves `*T` to the pointer type (so `@sizeOf(*T)` and
        // Type-arg positions keep working); on a value it is address-of.
        if (self.tokens.tag(self.tok) == .star) {
            const start = self.tokens.start(self.tok);
            self.advance();
            const operand = try self.parseUnary(pipe);
            return try self.createNode(start, .{ .unary_op = .{ .op = .address_of, .operand = operand } });
        }
        // `try X` — failable-attempt prefix. Joins the unary tier (binds
        // tighter than any binary op incl. `or`); right-recursive so prefixes
        // stack by adjacency (`xx try foo()` = `xx (try foo())`). Failability
        // of the operand is a sema check, not a parse-time restriction.
        if (self.tokens.tag(self.tok) == .kw_try) {
            try self.rejectInCleanup("try");
            const start = self.tokens.start(self.tok);
            self.advance();
            const operand = try self.parseUnary(pipe);
            return try self.createNode(start, .{ .try_expr = .{ .operand = operand } });
        }
        switch (self.tokens.tag(self.tok)) {
            .kw_return => return self.parseReturn(pipe, .single),
            .kw_raise, .kw_break, .kw_continue => return self.parseJump(pipe),
            else => {},
        }
        // `cast` is not a keyword — `cast(Type, value)` is an ordinary 2-arg
        // call, parsed by parsePostfix like any other.
        return self.parsePostfix(pipe);
    }

    /// `'raise' expr | 'break' | 'continue'` — with `return`, the jumps: each
    /// is an expression that produces no value. An operand is a whole
    /// expression, so nothing to the jump's right is outside it.
    fn parseJump(self: *Parser, pipe: PipeRole) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        switch (self.tokens.tag(self.tok)) {
            .kw_raise => {
                if (self.in_defer_body) {
                    return self.fail("`raise` is not allowed inside a `defer` body — an error during cleanup has no propagation target");
                }
                self.advance();
                const tag_expr = try self.parseExprRole(pipe);
                return try self.createNode(start, .{ .raise_expr = .{ .tag = tag_expr } });
            },
            .kw_break => {
                try self.rejectInCleanup("break");
                self.advance();
                return try self.createNode(start, .{ .break_expr = {} });
            },
            .kw_continue => {
                try self.rejectInCleanup("continue");
                self.advance();
                return try self.createNode(start, .{ .continue_expr = {} });
            },
            else => unreachable,
        }
    }

    const ReturnForm = enum {
        /// One operand: a `,` after it belongs to whatever the `return` stands in.
        single,
        /// The `return` opens a statement, so a `,` continues its values:
        /// `return a, b`, `return x = a, y = b`.
        list,
    };

    /// `'return' expr?` — the operand is absent where the expression the
    /// `return` stands in ends.
    fn parseReturn(self: *Parser, pipe: PipeRole, form: ReturnForm) anyerror!*Node {
        try self.rejectInCleanup("return");
        const start = self.tokens.start(self.tok);
        self.advance();
        if (self.atExprEnd()) return try self.createNode(start, .{ .return_expr = .{ .value = null } });
        if (form == .single) {
            const value = try self.parseExprRole(pipe);
            return try self.createNode(start, .{ .return_expr = .{ .value = value } });
        }
        var ret_elems = std.ArrayList(ast.TupleElement).empty;
        var ret_any_named = false;
        while (true) {
            if (self.isIdentLike() and self.peekNext() == .equal) {
                const fname = self.tokens.slice(self.tok);
                self.advance(); // skip name
                self.advance(); // skip '='
                const v = try self.parseExpr();
                try ret_elems.append(self.allocator, .{ .name = fname, .value = v });
                ret_any_named = true;
            } else {
                const v = try self.parseExpr();
                try ret_elems.append(self.allocator, .{ .name = null, .value = v });
            }
            if (self.tokens.tag(self.tok) == .comma) {
                self.advance();
                continue;
            }
            break;
        }
        const ret_value: *Node = if (ret_elems.items.len == 1 and !ret_any_named)
            ret_elems.items[0].value
        else
            try self.createNode(start, .{ .tuple_literal = .{ .elements = try ret_elems.toOwnedSlice(self.allocator) } });
        return try self.createNode(start, .{ .return_expr = .{ .value = ret_value } });
    }

    /// True at a token no expression starts with and one may end before: a
    /// separator, a closer, the `then` or `else` of an inline `if`, a range
    /// operator, or the `=>` or `{` that opens a header's body.
    fn atExprEnd(self: *const Parser) bool {
        const tag = self.tokens.tag(self.tok);
        return switch (tag) {
            .semicolon, .eof, .comma, .r_paren, .r_bracket, .r_brace => true,
            .kw_then, .kw_else, .fat_arrow => true,
            .l_brace => self.headerAtCursor() != null,
            else => rangeTokenInfo(tag) != null,
        };
    }

    fn parsePostfix(self: *Parser, pipe: PipeRole) anyerror!*Node {
        var expr = try self.parsePrimary(pipe);

        while (true) {
            if (self.tokens.tag(self.tok) == .l_paren) {
                self.advance();
                var args = std.ArrayList(*Node).empty;
                while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
                    if (args.items.len > 0) {
                        try self.expect(.comma);
                        if (self.tokens.tag(self.tok) == .r_paren) break;
                    }
                    // Spread operator: ..expr
                    if (self.tokens.tag(self.tok) == .dot_dot) {
                        const spread_start = self.tokens.start(self.tok);
                        self.advance();
                        const operand = try self.parseExpr();
                        try args.append(self.allocator, try self.createNode(spread_start, .{ .spread_expr = .{ .operand = operand } }));
                    } else if (self.isIdentLike() and self.peekNext() == .equal) {
                        // Named argument: `name = value` (specs: Named
                        // Arguments). Unambiguous — assignment is statement-
                        // only, and `==` lexes as one token.
                        const named_start = self.tokens.start(self.tok);
                        const arg_name = self.tokens.slice(self.tok);
                        self.advance(); // name
                        self.advance(); // '='
                        const value = try self.parseExpr();
                        try args.append(self.allocator, try self.createNode(named_start, .{ .named_arg = .{ .name = arg_name, .value = value } }));
                    } else {
                        try args.append(self.allocator, try self.parseExpr());
                    }
                }
                try self.expect(.r_paren);
                expr = try self.createNode(expr.span.start, .{ .call = .{ .callee = expr, .args = try args.toOwnedSlice(self.allocator) } });
            } else if (self.tokens.tag(self.tok) == .l_brace and self.juxtaposes(expr)) {
                // `expr { … }` — two adjacent expressions. Whether the block
                // constructs an aggregate or fuses as a trailing block is a
                // question for types, so both readings park in one node.
                expr = try self.parseJuxtaposition(expr);
                // Only DOT-led postfix continues the chain past the `}`
                // (`f() { … }.map()`); every other token ends it. Infix
                // continues in `parseBinary`, above this loop.
                if (self.tokens.tag(self.tok) != .dot) break;
            } else if (self.tokens.tag(self.tok) == .dot) {
                self.advance();
                if (self.tokens.tag(self.tok) == .l_brace) {
                    // `expr.{ |s| stmts }` — a self-trailing block binding the
                    // value's pointer to the header name or to `self`. It rides
                    // on a juxtaposition (settling copies it onto the aggregate)
                    // or a `.{ … }` primary; any other value gets its own node.
                    // A type designator followed by a field list is the
                    // separator-dot `Type.{…}` error.
                    if (expr.data == .juxtaposition or expr.data == .struct_literal) {
                        const attached = switch (expr.data) {
                            .juxtaposition => |jx| jx.init_block != null,
                            .struct_literal => |sl| sl.init_block != null,
                            else => unreachable,
                        };
                        if (attached) {
                            return self.fail("a struct literal already has a following block");
                        }
                        const start = self.tokens.start(self.tok);
                        try self.expect(.l_brace);
                        const name = try self.parseSelfBinder();
                        const block = try self.parseBlockBody(start);
                        switch (expr.data) {
                            .juxtaposition => |*jx| {
                                jx.init_block = block;
                                jx.init_block_self = name;
                            },
                            .struct_literal => |*sl| {
                                sl.init_block = block;
                                sl.init_block_self = name;
                            },
                            else => unreachable,
                        }
                        expr.span.end = block.span.end;
                    } else if (isNamedAggregatePrefix(expr) and self.braceOpensAsFieldList()) {
                        return self.failNamedAggregateDot();
                    } else {
                        const start = self.tokens.start(self.tok);
                        try self.expect(.l_brace);
                        const name = try self.parseSelfBinder();
                        const block = try self.parseBlockBody(start);
                        expr = try self.createNode(expr.span.start, .{ .self_block = .{ .operand = expr, .block = block, .binder = name } });
                    }
                } else if (self.tokens.tag(self.tok) == .l_bracket) {
                    // Typed array/vector literal: Type.[elem, ...]
                    self.advance(); // skip '['
                    var elements = std.ArrayList(*Node).empty;
                    while (self.tokens.tag(self.tok) != .r_bracket and self.tokens.tag(self.tok) != .eof) {
                        if (elements.items.len > 0) {
                            try self.expect(.comma);
                            if (self.tokens.tag(self.tok) == .r_bracket) break;
                        }
                        if (self.tokens.tag(self.tok) == .dot_dot) {
                            const sp_start = self.tokens.start(self.tok);
                            self.advance();
                            const operand = try self.parseExpr();
                            try elements.append(self.allocator, try self.createNode(sp_start, .{ .spread_expr = .{ .operand = operand } }));
                        } else {
                            const elem = try self.parseExpr();
                            try elements.append(self.allocator, elem);
                        }
                    }
                    try self.expect(.r_bracket);
                    expr = try self.createNode(expr.span.start, .{ .array_literal = .{
                        .elements = try elements.toOwnedSlice(self.allocator),
                        .type_expr = expr,
                    } });
                } else if (self.tokens.tag(self.tok) == .star) {
                    // Dereference: expr.*
                    self.advance();
                    expr = try self.createNode(expr.span.start, .{ .deref_expr = .{ .operand = expr } });
                } else if (self.dotMember()) |member| {
                    // Named field access: expr.field. A reserved keyword is a
                    // valid member name here — the leading dot disambiguates
                    // (`x.enum`, `E.struct`), so no backtick escape is needed.
                    expr = try self.createNode(expr.span.start, .{ .field_access = .{ .object = expr, .field = member.name, .field_is_raw = member.is_raw } });
                } else {
                    return self.fail("expected field name after '.'");
                }
            } else if (self.tokens.tag(self.tok) == .question_dot) {
                // Optional chaining: expr?.field
                self.advance();
                if (self.dotMember()) |member| {
                    expr = try self.createNode(expr.span.start, .{ .field_access = .{ .object = expr, .field = member.name, .field_is_raw = member.is_raw, .is_optional = true } });
                } else {
                    return self.fail("expected field name after '?.'");
                }
            } else if (self.tokens.tag(self.tok) == .l_bracket) {
                // Index or slice access: expr[expr] or expr[start..end]
                self.advance();
                if (rangeTokenInfo(self.tokens.tag(self.tok))) |rt| {
                    // Prefix form: [..end] / [..=end] / [..] — implicit 0 start
                    // (a start marker applies to it: [<..end] begins at 1).
                    self.advance();
                    if (rt.end_marked and self.tokens.tag(self.tok) == .r_bracket) {
                        return self.fail("a range with an explicit end marker ('..=' / '..<') requires an end expression — the open form is '..'");
                    }
                    const end_expr: ?*ast.Node = if (self.tokens.tag(self.tok) != .r_bracket)
                        try self.parseExpr()
                    else
                        null;
                    try self.expect(.r_bracket);
                    expr = try self.createNode(expr.span.start, .{ .slice_expr = .{
                        .object = expr,
                        .start = null,
                        .end = end_expr,
                        .start_exclusive = rt.start_exclusive,
                        .end_inclusive = rt.end_inclusive,
                    } });
                } else {
                    const first = try self.parseExpr();
                    if (rangeTokenInfo(self.tokens.tag(self.tok))) |rt| {
                        // [start..end] or [start..] — same bound-marker matrix
                        // as the for-header ranges.
                        self.advance();
                        if (rt.end_marked and self.tokens.tag(self.tok) == .r_bracket) {
                            return self.fail("a range with an explicit end marker ('..=' / '..<') requires an end expression — the open form is 'a..'");
                        }
                        const end_expr: ?*ast.Node = if (self.tokens.tag(self.tok) != .r_bracket)
                            try self.parseExpr()
                        else
                            null;
                        try self.expect(.r_bracket);
                        expr = try self.createNode(expr.span.start, .{ .slice_expr = .{
                            .object = expr,
                            .start = first,
                            .end = end_expr,
                            .start_exclusive = rt.start_exclusive,
                            .end_inclusive = rt.end_inclusive,
                        } });
                    } else {
                        // [index] — normal index access
                        try self.expect(.r_bracket);
                        expr = try self.createNode(expr.span.start, .{ .index_expr = .{
                            .object = expr,
                            .index = first,
                        } });
                    }
                }
            } else if (self.tokens.tag(self.tok) == .question_bang) {
                // Force unwrap: expr?!
                self.advance();
                expr = try self.createNode(expr.span.start, .{ .force_unwrap = .{ .operand = expr } });
            } else {
                break;
            }
        }

        return expr;
    }

    /// True when the current token is a bare identifier with text `word` — used
    /// for the contextual keywords `volatile` / `clobbers` that appear only
    /// inside an `asm { … }` body and are NOT globally reserved.
    fn isContextualWord(self: *const Parser, word: []const u8) bool {
        return self.tokens.tag(self.tok) == .identifier and std.mem.eql(u8, self.tokens.slice(self.tok), word);
    }

    /// Inline assembly expression (design §II.2–II.4):
    ///   `asm volatile? { "tmpl", [name]? "constraint" (-> Type | = expr), …,
    ///                     clobbers(.name, …) }`
    /// A flat, comma-separated brace block: the template first, then operands
    /// and an optional `clobbers(.…)` clause, source order preserved.
    fn parseAsmExpr(self: *Parser, start: u32) anyerror!*Node {
        self.advance(); // consume `asm`
        var is_volatile = false;
        if (self.isContextualWord("volatile")) {
            is_volatile = true;
            self.advance();
        }
        try self.expect(.l_brace);

        // First element: the template (a comptime string — `"..."` or `@string`).
        const template = try self.parseExpr();

        var operands = std.ArrayList(ast.AsmOperand).empty;
        var clobbers = std.ArrayList([]const u8).empty;

        while (self.tokens.tag(self.tok) == .comma) {
            self.advance(); // consume the separating comma
            if (self.tokens.tag(self.tok) == .r_brace) break; // trailing comma

            // `clobbers(.name, .name, …)` clause.
            if (self.isContextualWord("clobbers")) {
                self.advance();
                try self.expect(.l_paren);
                while (true) {
                    try self.expect(.dot);
                    if (self.tokens.tag(self.tok) != .identifier)
                        return self.fail("expected a clobber name after '.' in clobbers(...)");
                    try clobbers.append(self.allocator, self.tokens.slice(self.tok));
                    self.advance();
                    if (self.tokens.tag(self.tok) == .comma) {
                        self.advance();
                        continue;
                    }
                    break;
                }
                try self.expect(.r_paren);
                continue;
            }

            // Operand: `[name]? "constraint" (-> Type | = expr)`.
            var op_name: ?[]const u8 = null;
            if (self.tokens.tag(self.tok) == .l_bracket) {
                self.advance();
                if (self.tokens.tag(self.tok) != .identifier)
                    return self.fail("expected an operand name in '[...]'");
                op_name = self.tokens.slice(self.tok);
                self.advance();
                try self.expect(.r_bracket);
            }
            if (self.tokens.tag(self.tok) != .string_literal)
                return self.fail("expected a \"constraint\" string in asm operand");
            const craw = self.tokens.slice(self.tok);
            const constraint = craw[1 .. craw.len - 1]; // strip quotes
            self.advance();

            var role: ast.AsmOperand.Role = undefined;
            var payload: *Node = undefined;
            if (self.tokens.tag(self.tok) == .arrow) {
                self.advance();
                if (self.tokens.tag(self.tok) == .star) {
                    // `-> *place`: write-through output — an ordinary
                    // address-of expression (a pointer); lowering stores
                    // the asm result through it. The output does NOT join
                    // the result tuple. (A pointer-TYPED value output is
                    // not expressible here — spell it `-> usize` and cast.)
                    role = .out_place;
                    payload = try self.parseUnary(.bit_or);
                } else {
                    role = .out_value;
                    payload = try self.parseTypeExpr();
                }
            } else if (self.tokens.tag(self.tok) == .equal) {
                self.advance();
                role = .input;
                payload = try self.parseExpr();
            } else {
                return self.fail("expected '->' (output) or '=' (input) after the asm constraint");
            }
            try operands.append(self.allocator, .{
                .name = op_name,
                .constraint = constraint,
                .role = role,
                .payload = payload,
            });
        }

        try self.expect(.r_brace);
        return try self.createNode(start, .{ .asm_expr = .{
            .template = template,
            .is_volatile = is_volatile,
            .operands = try operands.toOwnedSlice(self.allocator),
            .clobbers = try clobbers.toOwnedSlice(self.allocator),
        } });
    }

    /// Top-level global assembly `asm { "tmpl", };` — template only. Rejects
    /// `volatile` and any operands/clobbers (design §II.2 Deviation 6).
    fn parseAsmGlobal(self: *Parser, start: u32) anyerror!*Node {
        self.advance(); // consume `asm`
        if (self.isContextualWord("volatile")) {
            return self.fail("global (top-level) asm cannot be `volatile`");
        }
        try self.expect(.l_brace);
        const template = try self.parseExpr();
        if (self.tokens.tag(self.tok) == .comma) self.advance(); // optional trailing comma
        if (self.tokens.tag(self.tok) != .r_brace) {
            return self.fail("global (top-level) asm takes no operands, inputs, or clobbers — only a template string");
        }
        try self.expect(.r_brace);
        try self.expectStatementEnd();
        return try self.createNode(start, .{ .asm_global = .{ .template = template } });
    }

    fn parsePrimary(self: *Parser, pipe: PipeRole) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        switch (self.tokens.tag(self.tok)) {
            .at_cpu_has => {
                self.advance();
                return try self.createNode(start, .{ .cpu_has = try self.parseCpuFeatureSet(start, "@cpu.has") });
            },
            .at_cpu_require, .at_cpu_enable => return self.fail("'@cpu.require' and '@cpu.enable' annotate a function; the expression is '@cpu.has(…)'"),
            .at_intrinsic => return self.fail("'@intrinsic' annotates a bodyless declaration in std/arch"),
            else => {},
        }
        if (self.tokens.tag(self.tok) == .at_identifier and std.mem.eql(u8, self.tokens.slice(self.tok), "@cpu"))
            return self.fail("'@cpu' takes one of the forms '@cpu.has(…)', '@cpu.require(…)' and '@cpu.enable(…)'");
        // `@Init` names a constraint, never a value a program builds: there is
        // no `@Init(T){ … }` literal and no `@Init` expression. Every other `@`
        // name is an ordinary type reference here — a declared contract takes
        // an aggregate literal (`@SourceSite{ … }`), and `@Vector(N, T)` is the
        // type an expression such as `@len(@Vector(3, f32))` names.
        if (self.tokens.tag(self.tok) == .at_identifier) {
            const at_name = self.tokens.slice(self.tok);
            if (contracts.isBoundOnly(at_name)) {
                return self.failFmt(
                    "'{s}' is a compiler-formed type — it has no literal form and cannot be named in an expression",
                    .{at_name},
                );
            }
            if (std.mem.eql(u8, at_name, caller_site_name)) {
                // `@caller` is the call site itself, so it can only be written
                // where a call supplies one: a parameter's default.
                if (!self.in_param_default) {
                    return self.fail("'@caller' is only legal in a parameter's default value: `site: @SourceSite = @caller`");
                }
                self.advance();
                return try self.createNode(start, .{ .caller_site = {} });
            }
            if (std.mem.eql(u8, at_name, default_value_name)) {
                self.advance();
                if (self.tokens.tag(self.tok) == .l_paren) {
                    return self.fail("'@default' takes no arguments: it is the default of its destination's type, `x : T = @default`");
                }
                return try self.createNode(start, .{ .default_value = {} });
            }
            if (std.mem.eql(u8, at_name, contracts.objc_call_head) or
                std.mem.eql(u8, at_name, contracts.jni_call_head) or
                std.mem.eql(u8, at_name, contracts.jni_static_call_head))
            {
                return try self.parseFfiAtCall(start, at_name);
            }
            self.advance();
            return try self.createNode(start, .{ .identifier = .{ .name = at_name } });
        }
        // Pack references in expression position:
        //   `$<pack_name>[<int_literal>]` → `pack_index_type_expr`
        //       (a single Type value)
        //   `$<pack_name>`                 → `comptime_pack_ref`
        //       (the whole pack as a []Type value)
        // Lowering routes each through `pack_arg_types` to either
        // a `const_type(TypeId)` or a `[]Type` aggregate of them.
        if (self.tokens.tag(self.tok) == .dollar) {
            self.advance();
            if (self.tokens.tag(self.tok) != .identifier) {
                return self.fail("expected pack name after '$'");
            }
            const pname = self.tokens.slice(self.tok);
            self.advance();
            if (self.tokens.tag(self.tok) == .l_bracket) {
                self.advance(); // skip '['
                if (self.tokens.tag(self.tok) != .int_literal) {
                    return self.fail("expected integer literal in pack index");
                }
                const idx_text = self.tokens.slice(self.tok);
                // Strip `_` separators / honor `0x`/`0o`/`0b` prefixes via the
                // shared literal parser (matches every other int-literal site).
                const idx_u64 = self.parseIntLiteralText(idx_text) orelse {
                    return self.fail("invalid integer literal in pack index");
                };
                const idx_val = std.math.cast(u32, idx_u64) orelse {
                    return self.fail("pack index out of range");
                };
                self.advance();
                try self.expect(.r_bracket);
                return try self.createNode(start, .{ .pack_index_type_expr = .{
                    .pack_name = pname,
                    .index = idx_val,
                } });
            }
            return try self.createNode(start, .{ .comptime_pack_ref = .{
                .pack_name = pname,
            } });
        }
        switch (self.tokens.tag(self.tok)) {
            .int_literal => {
                const text = self.tokens.slice(self.tok);
                // A bare integer literal is a non-negative magnitude — parse the
                // FULL u64 range (not i64) so a value with the high bit set
                // (`0xcbf29ce484222325`, `18446744073709551615`) is representable
                // in a `u64` context. Stored as the bit pattern; the fits-check
                // in lowering (`checkIntLiteralMagnitudeFits`) validates the
                // magnitude against the destination type's capacity.
                const value: i64 = @bitCast(self.parseIntLiteralText(text) orelse {
                    return self.fail("integer literal overflow");
                });
                self.advance();
                return try self.createNode(start, .{ .int_literal = .{ .value = value } });
            },
            .float_literal => {
                const text = self.tokens.slice(self.tok);
                // std.fmt.parseFloat rejects `_`, so strip all separators first.
                const stripped = try self.stripSeparators(text);
                defer self.allocator.free(stripped);
                const value = std.fmt.parseFloat(f64, stripped) catch {
                    return self.fail("float literal overflow");
                };
                if (!std.math.isFinite(value)) return self.fail("float literal overflow");
                self.advance();
                return try self.createNode(start, .{ .float_literal = .{ .value = value } });
            },
            .string_literal => {
                // raw includes quotes
                const raw = self.tokens.slice(self.tok);
                const inner = raw[1 .. raw.len - 1];
                unescape.checkString(inner) catch |err| return self.fail(unescape.escapeReason(err, .string));
                self.advance();
                return try self.createNode(start, .{ .string_literal = .{ .raw = inner } });
            },
            .raw_string_literal => {
                // @string heredoc — token span is content only, no stripping needed
                const raw = self.tokens.slice(self.tok);
                self.advance();
                return try self.createNode(start, .{ .string_literal = .{ .raw = raw, .form = .heredoc } });
            },
            .multiline_string_literal => {
                const joined = try self.joinRawLines(self.tokens.slice(self.tok));
                self.advance();
                return try self.createNode(start, .{ .string_literal = .{ .raw = joined, .form = .lines } });
            },
            .char_literal => {
                // raw includes the surrounding `'`s; strip them for the inner body.
                const raw = self.tokens.slice(self.tok);
                self.advance();
                const inner = raw[1 .. raw.len - 1];
                const value = unescape.decodeCharLiteral(inner) catch |err| {
                    return self.fail(unescape.charLiteralReason(err));
                };
                return try self.createNode(start, .{ .char_literal = .{ .value = value, .raw = inner } });
            },
            .kw_true => {
                self.advance();
                return try self.createNode(start, .{ .bool_literal = .{ .value = true } });
            },
            .kw_false => {
                self.advance();
                return try self.createNode(start, .{ .bool_literal = .{ .value = false } });
            },
            .kw_null => {
                self.advance();
                return try self.createNode(start, .{ .null_literal = {} });
            },
            .identifier => {
                const name = self.tokens.slice(self.tok);
                const is_raw = self.tokens.flagsOf(self.tok).is_raw;
                // A backtick raw identifier (`` `i32 ``) is NEVER type-classified —
                // it is always a value identifier, bypassing the reserved-type-name
                // rule. Only a bare spelling is checked for a type name
                // (e.g. i32, u8).
                if (!is_raw and Type.fromName(name) != null) {
                    self.advance();
                    return try self.createNode(start, .{ .type_expr = .{ .name = name } });
                }
                self.advance();
                return try self.createNode(start, .{ .identifier = .{ .name = name, .is_raw = is_raw } });
            },
            .kw_impl, .kw_ufcs => {
                // Contextual keywords used as identifiers in expressions
                const name = self.tokens.slice(self.tok);
                self.advance();
                return try self.createNode(start, .{ .identifier = .{ .name = name } });
            },
            .kw_asm => return self.parseAsmExpr(start),
            .dot => {
                self.advance();
                // Anonymous struct literal: .{ ... }
                if (self.tokens.tag(self.tok) == .l_brace) {
                    return self.parseStructLiteral(null, null, start);
                }
                // Array literal: .[expr, expr, ...]
                if (self.tokens.tag(self.tok) == .l_bracket) {
                    self.advance(); // skip '['
                    var elements = std.ArrayList(*Node).empty;
                    while (self.tokens.tag(self.tok) != .r_bracket and self.tokens.tag(self.tok) != .eof) {
                        if (elements.items.len > 0) {
                            try self.expect(.comma);
                            if (self.tokens.tag(self.tok) == .r_bracket) break;
                        }
                        if (self.tokens.tag(self.tok) == .dot_dot) {
                            const sp_start = self.tokens.start(self.tok);
                            self.advance();
                            const operand = try self.parseExpr();
                            try elements.append(self.allocator, try self.createNode(sp_start, .{ .spread_expr = .{ .operand = operand } }));
                        } else {
                            const elem = try self.parseExpr();
                            try elements.append(self.allocator, elem);
                        }
                    }
                    try self.expect(.r_bracket);
                    return try self.createNode(start, .{ .array_literal = .{ .elements = try elements.toOwnedSlice(self.allocator) } });
                }
                // `.( )` is not an aggregate literal: the one aggregate
                // literal is `.{ … }`.
                if (self.tokens.tag(self.tok) == .l_paren) {
                    return self.fail("'.( )' is not an aggregate literal — write '.{ … }'");
                }
                // Enum literal: .variant_name. A reserved keyword is a valid
                // variant name here — the leading dot disambiguates (`.enum`,
                // `.struct`), so no backtick escape is needed.
                const name = (self.dotMember() orelse
                    return self.fail("expected variant name, '{', '[', or '(' after '.'")).name;
                // Enum literal: .variant_name — parsePostfix handles optional (...) as a call
                return try self.createNode(start, .{ .enum_literal = .{ .name = name } });
            },
            .pipe => return self.parseClosure(start, pipe),
            .l_paren => {
                // Function-type literal: (T1, T2) -> R
                if (self.isFunctionTypeExprAtLParen()) {
                    return try self.parseTypeExpr();
                }
                self.advance(); // skip '('

                // Bare `(...)` is GROUPING ONLY. Product VALUES are written
                // `.{ … }`, so a named element, an empty group, a leading
                // spread, or a top-level comma is an error.
                if (self.tokens.tag(self.tok) == .identifier and self.peekNext() == .colon) {
                    return self.fail("product values use `.{ … }` (e.g. `t := .{a, b}`)");
                }
                if (self.tokens.tag(self.tok) == .r_paren) {
                    return self.fail("product values use `.{ … }` (e.g. `t := .{a, b}`)");
                }
                if (self.tokens.tag(self.tok) == .dot_dot) {
                    return self.fail("product values use `.{ … }` (e.g. `t := .{a, b}`)");
                }

                const first = try self.parseExpr();

                // A top-level comma is an error — products use `.{ … }`.
                if (self.tokens.tag(self.tok) == .comma) {
                    return self.fail("product values use `.{ … }` (e.g. `t := .{a, b}`)");
                }

                // No comma → grouping
                try self.expect(.r_paren);
                return first;
            },
            .kw_f32, .kw_f64, .kw_Type => {
                // Type keyword used as expression (for type aliases: SOME_TYPE :: f64;)
                const name = self.tokens.slice(self.tok);
                self.advance();
                return try self.createNode(start, .{ .type_expr = .{ .name = name } });
            },
            .kw_struct => {
                // Anonymous struct expression: struct { value: T; count: u32; }
                return try self.parseStructDecl("__anon", start, false);
            },
            .kw_enum => {
                // Anonymous enum expression: enum { variant: T; other: u32; }
                return try self.parseEnumDecl("__anon", start, false);
            },
            .kw_union => {
                // Anonymous C-style union expression: union { f: f32; i: i32; }
                return try self.parseUnionDecl("__anon", start, false);
            },
            .kw_if => {
                return self.parseIfExpr(pipe, .local);
            },
            .kw_match => {
                return self.parseMatchExpr(.local);
            },
            .kw_inline => {
                if (self.peekNext() != .kw_match) return self.fail("unexpected token in expression");
                self.advance(); // skip 'inline'
                const expr = try self.parseMatchExpr(.local);
                expr.data.match_expr.is_comptime = true;
                return expr;
            },
            .kw_while => {
                return self.parseWhileExpr();
            },
            .kw_for => {
                return self.parseForExpr(.local);
            },
            .kw_push => {
                return self.parsePushStmt();
            },
            .l_bracket, .question => {
                return try self.parseTypeExpr();
            },
            .l_brace => {
                return self.parseBlock();
            },
            .triple_minus => {
                self.advance();
                return try self.createNode(start, .{ .undef_literal = {} });
            },
            .at_run => {
                self.advance(); // skip '@run'
                const inner = try self.parseExprRole(pipe);
                return try self.createNode(start, .{ .comptime_expr = .{ .expr = inner } });
            },

            // An inline error set — a composition names its own members through
            // this operand. Bare `error` reaches sema as an identifier, so the
            // refused `error.X` spelling is named in the diagnostic.
            .kw_error => {
                if (self.peekNext() == .l_brace) {
                    const members = try self.parseErrorSetBody();
                    return try self.errorSetNode("__anon", start, false, members);
                }
                self.advance();
                return try self.createNode(start, .{ .identifier = .{ .name = "error" } });
            },
            .underscore_l_brace => return self.fail("`_{ … }` is a closure literal's env and follows its `|params|`; `.{ … }` is a struct literal"),
            else => {
                return self.fail("unexpected token in expression");
            },
        }
    }

    fn parseFfiAtCall(self: *Parser, start: u32, at_name: []const u8) anyerror!*Node {
        const kind: ast.FfiIntrinsicKind = if (std.mem.eql(u8, at_name, contracts.objc_call_head))
            .objc_call
        else if (std.mem.eql(u8, at_name, contracts.jni_static_call_head))
            .jni_static_call
        else
            .jni_call;
        self.advance(); // skip @JniCall / @ObjcCall / @JniStaticCall
        try self.expect(.l_paren);
        const ret_type = try self.parseTypeExpr();
        var args = std.ArrayList(*Node).empty;
        while (self.tokens.tag(self.tok) == .comma) {
            self.advance();
            if (self.tokens.tag(self.tok) == .r_paren) break;
            try args.append(self.allocator, try self.parseExpr());
        }
        try self.expect(.r_paren);
        return try self.createNode(start, .{ .ffi_intrinsic_call = .{
            .kind = kind,
            .return_type = ret_type,
            .args = try args.toOwnedSlice(self.allocator),
        } });
    }

    /// An `inline if` selects each `else if` of its chain at compile time as
    /// well: the arms it does not select are never lowered.
    fn markComptimeIfChain(expr: *Node) void {
        var node = expr;
        while (true) {
            node.data.if_expr.is_comptime = true;
            const next = node.data.if_expr.else_branch orelse return;
            if (next.data != .if_expr) return;
            node = next;
        }
    }

    fn parseIfExpr(self: *Parser, pipe: PipeRole, placement: Placement) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        self.advance(); // skip 'if'

        // Optional binding: if val := expr { ... }
        // Detect: identifier followed by :=
        if (self.tokens.tag(self.tok) == .identifier and self.peekNext() == .colon_equal) {
            const binding_name = self.tokens.slice(self.tok);
            const binding_span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
            const binding_is_raw = self.tokens.flagsOf(self.tok).is_raw;
            self.advance(); // skip identifier
            self.advance(); // skip :=
            const saved_if_cond = self.header;
            self.header = .{ .kind = .if_condition, .depth = self.tokens.depth(self.tok) };
            const source_expr = try self.parseExpr();
            self.header = saved_if_cond;
            const then_branch = try self.parseBlockAt(placement);
            var else_branch: ?*Node = null;
            if (self.atChainingElse()) {
                self.advance();
                if (self.tokens.tag(self.tok) == .kw_if) {
                    else_branch = try self.parseIfExpr(pipe, placement);
                } else {
                    else_branch = try self.parseBlockAt(placement);
                }
            }
            return try self.createNode(start, .{ .if_expr = .{
                .condition = source_expr,
                .then_branch = then_branch,
                .else_branch = else_branch,
                .is_inline = false,
                .binding_name = binding_name,
                .binding_span = binding_span,
                .binding_is_raw = binding_is_raw,
            } });
        }

        const saved_if_cond = self.header;
        self.header = .{ .kind = .if_condition, .depth = self.tokens.depth(self.tok) };
        const condition = try self.parseExpr();
        self.header = saved_if_cond;

        // Inline form: `if cond then? result (else result)?`. `then` delimits a
        // result whose first token would otherwise continue the condition; a `{`
        // right after the condition opens a block body instead.
        if (self.tokens.tag(self.tok) != .l_brace) {
            if (self.tokens.tag(self.tok) == .kw_then) self.advance();
            const then_branch = try self.parseExprRole(pipe);
            var else_branch: ?*Node = null;
            if (self.atChainingElse()) {
                self.advance();
                else_branch = try self.parseExprRole(pipe);
            }
            return try self.createNode(start, .{ .if_expr = .{
                .condition = condition,
                .then_branch = then_branch,
                .else_branch = else_branch,
                .is_inline = true,
            } });
        }

        // Block form: if cond { ... } else { ... }
        const then_branch = try self.parseBlockAt(placement);
        var else_branch: ?*Node = null;
        if (self.atChainingElse()) {
            self.advance();
            if (self.tokens.tag(self.tok) == .kw_if) {
                else_branch = try self.parseIfExpr(pipe, placement);
            } else {
                else_branch = try self.parseBlockAt(placement);
            }
        }
        return try self.createNode(start, .{ .if_expr = .{
            .condition = condition,
            .then_branch = then_branch,
            .else_branch = else_branch,
            .is_inline = false,
        } });
    }

    fn parseWhileExpr(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        self.advance(); // skip 'while'

        // Optional binding: while val := expr { ... }
        if (self.tokens.tag(self.tok) == .identifier and self.peekNext() == .colon_equal) {
            const binding_name = self.tokens.slice(self.tok);
            const binding_span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
            const binding_is_raw = self.tokens.flagsOf(self.tok).is_raw;
            self.advance(); // skip identifier
            self.advance(); // skip :=
            const saved_hdr = self.header;
            self.header = .{ .kind = .while_condition, .depth = self.tokens.depth(self.tok) };
            const source_expr = try self.parseExpr();
            self.header = saved_hdr;
            const body = try self.parseBlock();
            return try self.createNode(start, .{ .while_expr = .{
                .condition = source_expr,
                .body = body,
                .binding_name = binding_name,
                .binding_span = binding_span,
                .binding_is_raw = binding_is_raw,
            } });
        }

        const saved_hdr = self.header;
        self.header = .{ .kind = .while_condition, .depth = self.tokens.depth(self.tok) };
        const condition = try self.parseExpr();
        self.header = saved_hdr;
        const body = try self.parseBlock();

        return try self.createNode(start, .{ .while_expr = .{
            .condition = condition,
            .body = body,
        } });
    }

    fn parsePushStmt(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        self.advance(); // skip 'push'

        // `push` owns the LAST brace group as its body. Brace shape inside the
        // context expression splits `push Context { a = x } { body }` — one
        // juxtaposition, then the body — from `push ctx { body }`.
        const saved_hdr = self.header;
        self.header = .{ .kind = .push_context, .depth = self.tokens.depth(self.tok) };
        const context_expr = try self.parseExpr();
        self.header = saved_hdr;

        const body = try self.parseBlock();

        return try self.createNode(start, .{ .push_stmt = .{
            .context_expr = context_expr,
            .body = body,
        } });
    }

    fn parseForExpr(self: *Parser, placement: Placement) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        self.advance(); // skip 'for'

        var iterables = std.ArrayList(ast.ForIterable).empty;
        var captures = std.ArrayList(ast.ForCapture).empty;

        // Captures lead the header, closed by `in`: `for x, *y in xs, ys`.
        // Without `in` the header is iterables alone, so the `*` of
        // `for *p { }` is the prefix operator.
        if (self.forHeaderOpensWithCaptures()) {
            while (true) {
                var cap = ast.ForCapture{ .name = "" };
                if (self.tokens.tag(self.tok) == .star) {
                    cap.by_ref = true;
                    self.advance();
                }
                cap.name = self.tokens.slice(self.tok);
                cap.span = .{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
                cap.is_raw = self.tokens.flagsOf(self.tok).is_raw;
                self.advance();
                if (self.tokens.tag(self.tok) == .colon) {
                    self.advance();
                    cap.type_annotation = try self.parseTypeExpr();
                }
                try captures.append(self.allocator, cap);
                if (self.tokens.tag(self.tok) != .comma) break;
                self.advance();
            }
            try self.expect(.kw_in);
        }

        // Iterables: comma-separated, each a collection expression or a range
        // (`a..b`, `a..=b`, open `a..`).
        const saved_hdr = self.header;
        self.header = .{ .kind = .for_header, .depth = self.tokens.depth(self.tok) };
        while (true) {
            const expr = try self.parseExpr();
            var it = ast.ForIterable{ .expr = expr };
            if (rangeTokenInfo(self.tokens.tag(self.tok))) |rt| {
                it.is_range = true;
                it.start_exclusive = rt.start_exclusive;
                it.end_inclusive = rt.end_inclusive;
                self.advance();
                // End expression — absent for the open range `a..`: the
                // header continues (`,`) or the body starts (`{` / `=>`).
                const open = switch (self.tokens.tag(self.tok)) {
                    .comma, .l_brace, .fat_arrow => true,
                    else => false,
                };
                if (open) {
                    if (rt.end_marked) return self.fail("a range with an explicit end marker ('..=' / '..<') requires an end expression — the open form is 'a..'");
                } else {
                    it.range_end = try self.parseExpr();
                }
            }
            try iterables.append(self.allocator, it);
            if (self.tokens.tag(self.tok) != .comma) break;
            self.advance();
        }
        self.header = saved_hdr;

        if (captures.items.len != 0 and captures.items.len != iterables.items.len) {
            return self.fail("for capture count must match the iterable count — one capture per iterable");
        }
        if (iterables.items[0].is_range and iterables.items[0].range_end == null) {
            return self.fail("the first iterable must have a bounded length (it drives the loop) — an open range 'a..' may only follow it");
        }
        for (iterables.items, 0..) |it, i| {
            if (it.is_range and i < captures.items.len and captures.items[i].by_ref) {
                return self.fail("a range element cannot be captured by reference");
            }
        }

        // Body: a block, or the arrow form `=> stmt` (a full statement, so
        // assignments like `=> s += x;` work; parseStmt owns the `;`).
        var body: *Node = undefined;
        if (self.tokens.tag(self.tok) == .fat_arrow) {
            self.advance();
            // A braced body isolates the mark in `parseBlock`; the arrow body is
            // one statement parsed in place, so it isolates it here.
            const saved_produces = self.last_stmt_produces_value;
            defer self.last_stmt_produces_value = saved_produces;
            body = if (self.atModuleGroup(placement)) try self.parseBlockAt(.module) else try self.parseStmtAt(placement);
        } else {
            body = try self.parseBlockAt(placement);
        }

        return try self.createNode(start, .{ .for_expr = .{
            .iterables = try iterables.toOwnedSlice(self.allocator),
            .captures = try captures.toOwnedSlice(self.allocator),
            .body = body,
        } });
    }

    /// `match <subject> { case … }` — the subject is a header expression, so
    /// the `{` that closes it opens the arm list.
    fn parseMatchExpr(self: *Parser, placement: Placement) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        self.advance(); // skip 'match'
        const saved_hdr = self.header;
        self.header = .{ .kind = .match_subject, .depth = self.tokens.depth(self.tok) };
        const subject = try self.parseExpr();
        self.header = saved_hdr;
        return self.parseMatchBody(subject, start, placement);
    }

    fn parseMatchBody(self: *Parser, subject: *Node, start_pos: u32, placement: Placement) anyerror!*Node {
        try self.expect(.l_brace);
        // An arm body is its own statement list — an arm wrapper always carries
        // the arm's value, so the arms decide nothing about the statement the
        // `match` itself sits in.
        const saved_produces = self.last_stmt_produces_value;
        defer self.last_stmt_produces_value = saved_produces;
        var arms = std.ArrayList(ast.MatchArm).empty;
        while (self.tokens.tag(self.tok) == .kw_case) {
            const arm_start = self.tokens.start(self.tok);
            self.advance(); // skip 'case'
            // Allow keyword tokens (struct, enum, union) as type category names in match arms
            var pattern: *Node = if (self.tokens.tag(self.tok) == .kw_struct or self.tokens.tag(self.tok) == .kw_enum or self.tokens.tag(self.tok) == .kw_union) blk: {
                const name = self.tokens.slice(self.tok);
                self.advance();
                break :blk try self.createNode(arm_start, .{ .identifier = .{ .name = name } });
            } else if (self.isIdentLike() and self.peekNext() == .l_paren)
                // An instantiation spelling names a type in arm position
                // (`case Buffer(f32):`, nested `case Buffer(Buffer(f32)):`).
                // A name followed by `(` can only be a parameterized type
                // here — the arm value grammar has no call form.
                try self.parseTypeExpr()
            else if (self.tokens.tag(self.tok) == .dollar or (self.tokens.tag(self.tok) == .star and self.peekNext() == .dollar))
                // A pattern that captures the subject (`case $S:`) or a
                // pointer's pointee (`case *$P:`).
                try self.parseTypeExpr()
            else if (self.tokens.tag(self.tok) == .l_paren and self.tagAfterParenGroup() == .colon)
                // A result list (`case (R, !$E):`).
                try self.parseTypeExpr()
            else
                try self.parsePrimary(.bit_or); // .variant
            // Qualified arm (`Set.Member`, `ns.Set.Member`): a field_access path.
            while (self.tokens.tag(self.tok) == .dot and self.peekNext() == .identifier and
                (pattern.data == .identifier or pattern.data == .field_access))
            {
                self.advance();
                const member = self.dotMember().?;
                pattern = try self.createNode(pattern.span.start, .{ .field_access = .{ .object = pattern, .field = member.name, .field_is_raw = member.is_raw } });
            }
            try self.expect(.colon);

            // Optional payload capture: `|ident|`. An arm with no payload
            // carries no pipes (`case .none: 0`).
            var capture: ?[]const u8 = null;
            var capture_span: ?ast.Span = null;
            var capture_is_raw = false;
            if (self.tokens.tag(self.tok) == .pipe) {
                self.advance(); // '|'
                if (self.tokens.tag(self.tok) != .identifier) {
                    return self.fail("expected a payload binding name in `case .variant: |name|`");
                }
                capture = self.tokens.slice(self.tok);
                capture_span = .{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
                capture_is_raw = self.tokens.flagsOf(self.tok).is_raw;
                self.advance(); // ident
                try self.expect(.pipe);
            }

            if (self.tokens.tag(self.tok) == .kw_break) {
                self.advance();
                // The arm's `break` ends like a `break` statement anywhere.
                try self.expectStatementEnd();
                const body = try self.createNode(arm_start, .{ .block = .{ .stmts = &.{} } });
                try arms.append(self.allocator, .{ .pattern = pattern, .body = body, .is_break = true, .capture = capture, .capture_span = capture_span, .capture_is_raw = capture_is_raw });
            } else {
                const body = if (self.atModuleGroup(placement)) try self.parseBlockAt(.module) else body: {
                    const stmts_start = self.tokens.start(self.tok);
                    var stmts = std.ArrayList(*Node).empty;
                    while (self.tokens.tag(self.tok) != .kw_case and self.tokens.tag(self.tok) != .kw_else and self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
                        try stmts.append(self.allocator, try self.parseStmtAt(placement));
                    }
                    // The wrapper yields its last statement's value — which, for a
                    // braced-block arm body, is that inner block's own value.
                    break :body try self.createNode(stmts_start, .{ .block = .{ .stmts = try stmts.toOwnedSlice(self.allocator), .produces_value = true } });
                };
                try arms.append(self.allocator, .{ .pattern = pattern, .body = body, .is_break = false, .capture = capture, .capture_span = capture_span, .capture_is_raw = capture_is_raw });
            }
        }
        // Optional else arm (default)
        if (self.tokens.tag(self.tok) == .kw_else) {
            const else_start = self.tokens.start(self.tok);
            self.advance(); // skip 'else'
            try self.expect(.colon);
            const body = if (self.atModuleGroup(placement)) try self.parseBlockAt(.module) else body: {
                var stmts = std.ArrayList(*Node).empty;
                while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
                    try stmts.append(self.allocator, try self.parseStmtAt(placement));
                }
                break :body try self.createNode(else_start, .{ .block = .{ .stmts = try stmts.toOwnedSlice(self.allocator), .produces_value = true } });
            };
            try arms.append(self.allocator, .{ .pattern = null, .body = body, .is_break = false });
        }
        try self.expect(.r_brace);
        return try self.createNode(start_pos, .{ .match_expr = .{ .subject = subject, .arms = try arms.toOwnedSlice(self.allocator) } });
    }

    /// A braced body at module placement is a declaration group.
    fn atModuleGroup(self: *Parser, placement: Placement) bool {
        return placement == .module and self.tokens.tag(self.tok) == .l_brace;
    }

    fn isErrorContractCall(self: *Parser) bool {
        return self.tokens.tag(self.tok) == .at_identifier and
            std.mem.eql(u8, self.tokens.slice(self.tok), "@error") and
            self.peekTag(1) == .l_paren;
    }

    /// `@error("message");` — a compile-time diagnostic. Usable as a statement or
    /// a top-level item; the message fires only when the node reaches live decls
    /// (the flatten pass drops it in non-taken `inline if` arms).
    fn parseErrorDirective(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        self.advance(); // skip '@error'
        try self.expect(.l_paren);
        if (self.tokens.tag(self.tok) != .string_literal) {
            return self.fail("expected a string message in '@error(...)'");
        }
        const raw = self.tokens.slice(self.tok);
        const message = raw[1 .. raw.len - 1];
        self.advance();
        try self.expect(.r_paren);
        try self.expectStatementEnd();
        return try self.createNode(start, .{ .error_directive = .{ .message = message } });
    }

    fn isTestDeclHead(self: *Parser) bool {
        return self.tokens.tag(self.tok) == .at_identifier and
            std.mem.eql(u8, self.tokens.slice(self.tok), contracts.test_head) and
            self.peekTag(1) == .l_paren;
    }

    /// `@test("name", stage = .both, checkLeaks = false, serial = true, skip = "reason") { ... }`
    fn parseTestDecl(self: *Parser) anyerror!*Node {
        const start = self.tokens.start(self.tok);
        self.advance(); // skip '@test'
        try self.expect(.l_paren);
        if (self.tokens.tag(self.tok) != .string_literal) {
            return self.fail("expected a string test name as the first argument to '@test(...)'");
        }
        const raw_name = self.tokens.slice(self.tok);
        const name_span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
        const inner_name = raw_name[1 .. raw_name.len - 1];
        unescape.checkString(inner_name) catch |err| return self.fail(unescape.escapeReason(err, .string));
        const name = try unescape.unescapeString(self.allocator, inner_name);
        self.advance();

        var stage: ast.TestStage = .runtime;
        var check_leaks: bool = true;
        var serial: bool = false;
        var skip: ?[]const u8 = null;

        var seen_stage = false;
        var seen_check_leaks = false;
        var seen_serial = false;
        var seen_skip = false;

        while (self.tokens.tag(self.tok) == .comma) {
            self.advance();
            if (self.tokens.tag(self.tok) == .r_paren) break; // allow trailing comma
            if (!self.isIdentLike()) {
                return self.fail("expected option name ('stage', 'checkLeaks', 'serial', or 'skip') in '@test(...)'");
            }
            const opt_name = self.tokens.slice(self.tok);
            self.advance();
            try self.expect(.equal);

            if (std.mem.eql(u8, opt_name, "stage")) {
                if (seen_stage) return self.fail("duplicate 'stage' option in '@test(...)'");
                seen_stage = true;
                try self.expect(.dot);
                if (!self.isIdentLike()) return self.fail("expected '.runtime', '.comptime', or '.both' for '@test' stage");
                const variant = self.tokens.slice(self.tok);
                if (std.mem.eql(u8, variant, "runtime")) {
                    stage = .runtime;
                } else if (std.mem.eql(u8, variant, "comptime")) {
                    stage = .comptime_;
                } else if (std.mem.eql(u8, variant, "both")) {
                    stage = .both;
                } else {
                    return self.fail("invalid '@test' stage — expected '.runtime', '.comptime', or '.both'");
                }
                self.advance();
            } else if (std.mem.eql(u8, opt_name, "checkLeaks")) {
                if (seen_check_leaks) return self.fail("duplicate 'checkLeaks' option in '@test(...)'");
                seen_check_leaks = true;
                if (self.tokens.tag(self.tok) == .kw_true) {
                    check_leaks = true;
                    self.advance();
                } else if (self.tokens.tag(self.tok) == .kw_false) {
                    check_leaks = false;
                    self.advance();
                } else {
                    return self.fail("expected 'true' or 'false' for '@test' checkLeaks");
                }
            } else if (std.mem.eql(u8, opt_name, "serial")) {
                if (seen_serial) return self.fail("duplicate 'serial' option in '@test(...)'");
                seen_serial = true;
                if (self.tokens.tag(self.tok) == .kw_true) {
                    serial = true;
                    self.advance();
                } else if (self.tokens.tag(self.tok) == .kw_false) {
                    serial = false;
                    self.advance();
                } else {
                    return self.fail("expected 'true' or 'false' for '@test' serial");
                }
            } else if (std.mem.eql(u8, opt_name, "skip")) {
                if (seen_skip) return self.fail("duplicate 'skip' option in '@test(...)'");
                seen_skip = true;
                if (self.tokens.tag(self.tok) == .kw_null) {
                    skip = null;
                    self.advance();
                } else if (self.tokens.tag(self.tok) == .string_literal) {
                    const sraw = self.tokens.slice(self.tok);
                    const sinner = sraw[1 .. sraw.len - 1];
                    unescape.checkString(sinner) catch |err| return self.fail(unescape.escapeReason(err, .string));
                    skip = try unescape.unescapeString(self.allocator, sinner);
                    self.advance();
                } else {
                    return self.fail("expected a string reason or 'null' for '@test' skip");
                }
            } else {
                return self.fail("unknown '@test' option — expected 'stage', 'checkLeaks', 'serial', or 'skip'");
            }
        }

        try self.expect(.r_paren);
        const body = try self.parseBlock();
        if (self.tokens.tag(self.tok) == .semicolon) self.advance();
        return try self.createNode(start, .{ .test_decl = .{
            .name = name,
            .name_span = name_span,
            .body = body,
            .stage = stage,
            .check_leaks = check_leaks,
            .serial = serial,
            .skip = skip,
        } });
    }

    /// Parse `@context.extend name: Type = default;` — a field of the
    /// program's assembled Context. `current` is the directive token.
    fn parseContextExtend(self: *Parser, start: u32) anyerror!*Node {
        self.advance();
        if (!self.isIdentLike()) {
            return self.fail("expected field name after '@context.extend'");
        }
        const field_name = self.tokens.slice(self.tok);
        const field_name_span = ast.Span{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) };
        self.advance();
        try self.expect(.colon);
        const type_node = try self.parseTypeExpr();
        var default_node: ?*Node = null;
        if (self.tokens.tag(self.tok) == .equal) {
            self.advance();
            default_node = try self.parseExpr();
        }
        try self.expectStatementEnd();
        return try self.createNode(start, .{ .context_extend_decl = .{
            .name = field_name,
            .name_span = field_name_span,
            .type_expr = type_node,
            .default_expr = default_node,
        } });
    }

    /// The exact token pair `Closure`+`(` that opens a type constructor. A
    /// backtick-raw spelling is an ordinary identifier.
    fn atTypeConstructorHead(self: *Parser) bool {
        if (self.tokens.tag(self.tok) != .identifier) return false;
        if (self.tokens.flagsOf(self.tok).is_raw) return false;
        if (self.peekNext() != .l_paren) return false;
        const name = self.tokens.slice(self.tok);
        return std.mem.eql(u8, name, "Closure");
    }

    /// Closure type body: `(params...) -> R` after a `Closure` head; `current`
    /// must be at the opening `(`.
    ///   Variadic-pack trailing form: `Closure(Prefix..., ..$pack) -> R` binds
    ///   `pack` to a heterogeneous comptime type list at impl match time.
    fn parseClosureTypeBody(self: *Parser, start: u32) anyerror!*Node {
        self.advance(); // skip '('
        var param_types = std.ArrayList(*Node).empty;
        var param_names = std.ArrayList(?[]const u8).empty;
        var has_names = false;
        var pack_name: ?[]const u8 = null;
        var pack_projection: ?[]const u8 = null;
        var pack_sigil = false;
        while (self.tokens.tag(self.tok) != .r_paren and self.tokens.tag(self.tok) != .eof) {
            if (param_types.items.len > 0) {
                try self.expect(.comma);
                if (self.tokens.tag(self.tok) == .r_paren) break; // trailing comma ok
            }
            // Trailing pack marker: `..$name` or `..pack.Arg` (terminal only).
            if (self.tokens.tag(self.tok) == .dot_dot) {
                self.advance(); // skip '..'
                if (self.tokens.tag(self.tok) == .dollar) {
                    pack_sigil = true;
                    self.advance();
                }
                if (!self.isIdentLike()) {
                    return self.fail("expected pack name after '..' in Closure type");
                }
                pack_name = self.tokens.slice(self.tok);
                self.advance();
                // Optional projection: `..sources.T` picks a type-arg per element.
                if (self.tokens.tag(self.tok) == .dot) {
                    self.advance(); // skip '.'
                    if (!self.isIdentLike()) {
                        return self.fail("expected projection name after '.' in Closure pack");
                    }
                    pack_projection = self.tokens.slice(self.tok);
                    self.advance();
                }
                // Pack must be the LAST item — only `)` accepted next.
                if (self.tokens.tag(self.tok) != .r_paren) {
                    return self.fail("variadic pack must be the last parameter in Closure type");
                }
                break;
            }
            // Check for optional param name: `name: Type`
            if (self.tokens.tag(self.tok) == .identifier and self.peekNext() == .colon) {
                const pname = self.tokens.slice(self.tok);
                self.advance(); // skip name
                self.advance(); // skip ':'
                try param_names.append(self.allocator, pname);
                has_names = true;
            } else {
                try param_names.append(self.allocator, null);
            }
            try param_types.append(self.allocator, try self.parseTypeExpr());
        }
        try self.expect(.r_paren);
        var return_type: ?*Node = null;
        if (self.tokens.tag(self.tok) == .arrow) {
            self.advance();
            // A failable closure return is the canonical parenthesized
            // list `Closure(i64) -> (i64, !E)` (parseFnReturnType rejects
            // the bare `Closure(i64) -> i64 !E` spelling).
            return_type = try self.parseFnReturnType();
        }
        return try self.createNode(start, .{ .closure_type_expr = .{
            .param_types = try param_types.toOwnedSlice(self.allocator),
            .param_names = if (has_names) try param_names.toOwnedSlice(self.allocator) else null,
            .return_type = return_type,
            .pack_name = pack_name,
            .pack_projection = pack_projection,
            .pack_sigil = pack_sigil,
        } });
    }

    /// The tag after the `)` matching the current `(`, or null when no matching
    /// `)` is found before EOF.
    fn peekPastParens(self: *Parser) ?Tag {
        const close = self.tokens.scanBalanced(self.tok, .l_paren, .r_paren) orelse return null;
        return self.tokens.tag(self.tokens.next(close));
    }

    /// Returns true when the current `(` opens a function-type literal
    /// `(T1, T2) -> R` rather than a grouping.
    fn isFunctionTypeExprAtLParen(self: *Parser) bool {
        const close = self.tokens.scanBalanced(self.tok, .l_paren, .r_paren) orelse return false;
        return self.tokens.tag(self.tokens.next(close)) == .arrow;
    }

    /// `|params| body` — the closure literal, parsed where a primary starts.
    /// After a completed operand `|` is bitwise OR, so only this position ever
    /// reaches here; `||` is two `|` tokens around an empty list.
    fn parseClosure(self: *Parser, start: u32, pipe: PipeRole) anyerror!*Node {
        try self.expect(.pipe);
        const param_list = try self.parseParamsUntil(.pipe);
        // A closure carries an sx environment, so it has no C signature to hang
        // a tail on; the C-variadic function pointer is a function TYPE.
        if (param_list.is_c_variadic) {
            return self.failAt(param_list.tail_span, "C-variadic function pointers use '(fixed, ...) -> R @abi(.c)'; Closure values carry an sx environment");
        }
        const params = param_list.params;
        const env = try self.parseEnv();

        var return_type: ?*Node = null;
        if (self.tokens.tag(self.tok) == .arrow) {
            self.advance();
            return_type = try self.parseFnReturnType();
        }

        const boundary = self.beginFunctionBoundary();
        defer self.endFunctionBoundary(boundary);

        const body = if (self.tokens.tag(self.tok) == .l_brace)
            try self.parseBlock()
        else
            try self.parseExprRole(pipe);
        const type_params = try self.collectTypeParams(params);
        return try self.createNode(start, .{ .lambda = .{
            .params = params,
            .return_type = return_type,
            .body = body,
            .type_params = type_params,
            .env = env orelse &.{},
            .has_env = env != null,
        } });
    }

    /// The `_{ n, name = expr, … }` env, when the cursor is on its `_{`; null
    /// otherwise. Every field is named — the name the body reads, bound to the
    /// expression as it stands where the literal is written; bare `n` is
    /// `n = n`.
    fn parseEnv(self: *Parser) anyerror!?[]const ast.EnvField {
        if (self.tokens.tag(self.tok) != .underscore_l_brace) return null;
        self.advance(); // skip '_{'
        var fields = std.ArrayList(ast.EnvField).empty;
        while (self.tokens.tag(self.tok) != .r_brace and self.tokens.tag(self.tok) != .eof) {
            if (fields.items.len > 0) {
                try self.expect(.comma);
                if (self.tokens.tag(self.tok) == .r_brace) break;
            }
            if (!self.isIdentLike()) return self.fail(env_field_shape);
            const name = self.tokens.slice(self.tok);
            const name_start = self.tokens.start(self.tok);
            self.advance(); // name
            switch (self.tokens.tag(self.tok)) {
                .equal => {
                    self.advance(); // '='
                    try fields.append(self.allocator, .{ .name = name, .value = try self.parseExpr() });
                },
                .comma, .r_brace => {
                    const copy = try self.createNode(name_start, .{ .identifier = .{ .name = name } });
                    try fields.append(self.allocator, .{ .name = name, .value = copy });
                },
                else => return self.failAt(.{ .start = name_start, .end = name_start + @as(u32, @intCast(name.len)) }, env_field_shape),
            }
        }
        try self.expect(.r_brace);
        return try fields.toOwnedSlice(self.allocator);
    }

    const env_field_shape = "an env field is `n` or `n = expr`";

    const FunctionBoundary = struct {
        defer_body: bool,
    };

    /// A closure or trailing-block body is a function boundary: cleanup-body
    /// flags do not apply inside it.
    fn beginFunctionBoundary(self: *Parser) FunctionBoundary {
        const saved: FunctionBoundary = .{ .defer_body = self.in_defer_body };
        self.in_defer_body = false;
        return saved;
    }

    fn endFunctionBoundary(self: *Parser, saved: FunctionBoundary) void {
        self.in_defer_body = saved.defer_body;
    }

    /// The name a self-trailing block binds the value's pointer to, with the
    /// `{` of `.{ … }` already consumed: the `|name|` header's, or `self`.
    fn parseSelfBinder(self: *Parser) anyerror![]const u8 {
        if (self.tokens.tag(self.tok) != .pipe) return "self";
        self.advance();
        if (self.tokens.tag(self.tok) != .identifier or self.peekNext() != .pipe) {
            return self.fail("a self-trailing block's header binds one name: `.{ |s| … }`");
        }
        const name = self.tokens.slice(self.tok);
        self.advance(); // name
        self.advance(); // '|'
        return name;
    }

    /// Returns true if the current token can be used as an identifier name.
    /// Includes actual identifiers plus contextual keywords that are only
    /// keywords in specific syntactic positions (e.g., `impl`, `ufcs`).
    fn isIdentLike(self: *const Parser) bool {
        return switch (self.tokens.tag(self.tok)) {
            .identifier, .kw_impl, .kw_ufcs => true,
            else => false,
        };
    }

    fn isFunctionDef(self: *Parser) bool {
        const tag = self.peekPastParens() orelse return false;
        // `(T1, T2) -> R` without a trailing body (`{`, `=>`, or a linkage/
        // builtin marker) is a function-type literal, not a function def.
        if (tag == .arrow) return self.hasFnBodyAfterArrow();
        // `@extern(…)`/`@export(…)`: a linkage attribute (e.g. `f :: () @extern();`
        // with no return type) marks a fn decl just like `@abi(…)`.
        // `@set` is a bodied accessor with NO return type, so it sits directly
        // after `)` (`(self, v) @set { … }`) — a fn-def marker like `{`/`=>`.
        return tag == .l_brace or tag == .fat_arrow or tag == .at_set or tag == .at_abi or tag == .at_extern or tag == .at_export or
            tag == .at_intrinsic or tag == .at_cpu_require or tag == .at_cpu_enable or tag == .at_align or tag == .at_section;
    }

    fn hasFnBodyAfterArrow(self: *Parser) bool {
        const saved = self.tok;
        defer self.tok = saved;
        const paren_close = self.tokens.scanBalanced(self.tok, .l_paren, .r_paren) orelse return false;
        self.tok = self.tokens.next(paren_close); // skip past ')'
        if (self.tokens.tag(self.tok) != .arrow) return false;
        self.advance(); // skip '->'
        while (self.tokens.tag(self.tok) != .eof) {
            // An inline `struct { … }` / `union { … }` / `enum { … }` return
            // type: the brace group after the keyword belongs to the TYPE,
            // not the body — skip it balanced and keep scanning for the real
            // body `{`. The bodyless alias edge still holds:
            // `F :: () -> struct { x: i64; };` resumes the scan at `;`,
            // finds no body, and classifies as a type alias. The keyword also
            // spells a dotted member (`-> @typeInfo(T).struct.fields[i].type
            // { … }`), so with no `{` after it the scan reads on.
            if (self.tokens.tag(self.tok) == .kw_struct or self.tokens.tag(self.tok) == .kw_union or
                self.tokens.tag(self.tok) == .kw_enum)
            {
                self.advance(); // the keyword
                if (self.tokens.tag(self.tok) != .l_brace) continue;
                // On an unterminated type brace group, park at `.eof` so the
                // outer scan ends without finding a body.
                if (self.tokens.scanBalanced(self.tok, .l_brace, .r_brace)) |brace_close| {
                    self.tok = self.tokens.next(brace_close);
                } else {
                    self.tok = self.tokens.last();
                }
                continue;
            }
            // The channel `!error {}`: its brace group belongs to the type.
            if (self.tokens.tag(self.tok) == .bang and self.tokens.tag(self.tokens.next(self.tok)) == .kw_error) {
                self.advance(); // '!'
                self.advance(); // 'error'
                if (self.tokens.tag(self.tok) != .l_brace) continue;
                if (self.tokens.scanBalanced(self.tok, .l_brace, .r_brace)) |brace_close| {
                    self.tok = self.tokens.next(brace_close);
                } else {
                    self.tok = self.tokens.last();
                }
                continue;
            }
            if (self.tokens.tag(self.tok) == .fat_arrow) return true;
            if (self.tokens.tag(self.tok) == .l_brace) return true;
            if (self.tokens.tag(self.tok) == .at_get) return true; // `-> R @get => …` is a fn def
            if (self.tokens.tag(self.tok) == .at_set) return true; // `-> R @set { … }` is a fn def
            switch (self.tokens.tag(self.tok)) {
                .at_intrinsic, .at_cpu_require, .at_cpu_enable, .at_align, .at_section => return true,
                else => {},
            }
            // A linkage attribute after the return type: `-> R @extern();` /
            // `-> R @export() { … }` (and `-> R @abi(.c) @extern()`). Marks a fn def.
            if (self.tokens.tag(self.tok) == .at_extern or self.tokens.tag(self.tok) == .at_export) return true;
            if (self.tokens.tag(self.tok) == .identifier or self.tokens.tag(self.tok).isTypeKeyword() or
                // `@abi(…)` states a convention, not a body: `-> R @abi(.c) { … }`
                // is a definition and `-> R @abi(.c);` a function-type alias, so
                // the scan reads through the annotation to whatever follows.
                // (Its `(`/`.`/name/`)` tokens are already skipped below.)
                self.tokens.tag(self.tok) == .at_abi or
                // A compiler-formed `@Init(T)` is a type spelling like any
                // other here: skipping it keeps the scan on course to the body
                // brace, so the decl is classified as a fn DEF and the
                // return-position refusal lands on the return type.
                self.tokens.tag(self.tok) == .at_identifier or
                // `..` spells a pack in a return type (`-> Closure(..A) -> R`),
                // so it is one more type token the scan reads through.
                self.tokens.tag(self.tok) == .dot or self.tokens.tag(self.tok) == .dot_dot or
                self.tokens.tag(self.tok) == .dollar or
                self.tokens.tag(self.tok) == .l_bracket or self.tokens.tag(self.tok) == .r_bracket or
                self.tokens.tag(self.tok) == .l_paren or self.tokens.tag(self.tok) == .r_paren or
                self.tokens.tag(self.tok) == .comma or self.tokens.tag(self.tok) == .int_literal or
                // Arithmetic operators appear in a const-expression dimension /
                // lane / value-param in a return type: `-> [N + 1]f32`,
                // `-> @Vector(N + 1, f32)`. They must be skipped while scanning
                // for the body brace, else the decl is misread as a bodyless
                // function-type alias and the `{` body errors as "expected ';'".
                // (`.star` doubles as the pointer sigil and is already listed.)
                self.tokens.tag(self.tok) == .star or self.tokens.tag(self.tok) == .slash or
                self.tokens.tag(self.tok) == .percent or self.tokens.tag(self.tok) == .plus or
                self.tokens.tag(self.tok) == .minus or self.tokens.tag(self.tok) == .question or
                self.tokens.tag(self.tok) == .bang or self.tokens.tag(self.tok) == .kw_as or
                // `|` composes the sets of a channel: `-> !(A | B)`.
                self.tokens.tag(self.tok) == .pipe or
                // A named multi-return slot DEFAULT (`-> (sum: i32 = 0, …)`):
                // skip the `=` and the value expression's literal tokens so the
                // scan keeps going to the body `{`, instead of misreading the
                // decl as a bodyless function-type alias.
                self.tokens.tag(self.tok) == .equal or self.tokens.tag(self.tok) == .float_literal or
                self.tokens.tag(self.tok) == .string_literal or self.tokens.tag(self.tok) == .char_literal or
                self.tokens.tag(self.tok) == .kw_true or self.tokens.tag(self.tok) == .kw_false or
                self.tokens.tag(self.tok) == .colon or self.tokens.tag(self.tok) == .arrow)
            {
                self.advance();
            } else break;
        }
        return false;
    }

    /// `@abi(.c)` or `@abi(.naked)`; `.default` when the current token is
    /// not `@abi`.
    fn parseOptionalAbi(self: *Parser) anyerror!ast.ABI {
        if (self.tokens.tag(self.tok) != .at_abi) return .default;
        self.advance();
        try self.expect(.l_paren);
        if (self.tokens.tag(self.tok) != .dot)
            return self.fail("'@abi' takes the ABI name: '@abi(.c)', '@abi(.win64)' or '@abi(.naked)'");
        self.advance();
        if (self.tokens.tag(self.tok) != .identifier)
            return self.fail("expected ABI name ('.c', '.win64' or '.naked') after '.'");
        const abi_name = self.tokens.slice(self.tok);
        const abi: ast.ABI = if (std.mem.eql(u8, abi_name, "c"))
            .c
        else if (std.mem.eql(u8, abi_name, "win64"))
            .win64
        else if (std.mem.eql(u8, abi_name, "naked"))
            .naked
        else
            return self.fail("unknown ABI (expected '.c', '.win64' or '.naked')");
        self.advance();
        try self.expect(.r_paren);
        return abi;
    }

    const Linkage = struct {
        modifier: ast.ExternExportModifier,
        lib: ?[]const u8 = null,
        name: ?[]const u8 = null,
    };

    /// The arguments a declaration admits in `@extern(…)` / `@export(…)`.
    const LinkageArgs = enum {
        /// A function or a global: `@extern(LIB, "sym")`, either slot
        /// optional; `@export("sym")`, the slot optional.
        lib_and_symbol,
        /// A struct: `@extern(LIB)`, the slot optional; `@export()`.
        lib,
        /// A runtime class: `@extern()` or `@export()`.
        none,
    };

    /// `@extern(…)` or `@export(…)`, the attribute token current. LIB may be
    /// a dotted path. An `@export` defines its symbol here, so it names no
    /// library.
    fn parseLinkage(self: *Parser, args: LinkageArgs) anyerror!Linkage {
        const is_extern = self.tokens.tag(self.tok) == .at_extern;
        self.advance();
        try self.expect(.l_paren);
        var out: Linkage = .{ .modifier = if (is_extern) .extern_ else .export_ };
        const admits_symbol = args == .lib_and_symbol;
        var wants_symbol = admits_symbol;
        if (is_extern and args != .none and self.tokens.tag(self.tok) == .identifier) {
            out.lib = (try self.parseQualifiedName()).name;
            wants_symbol = admits_symbol and self.tokens.tag(self.tok) == .comma;
            if (wants_symbol) {
                self.advance();
                if (self.tokens.tag(self.tok) != .string_literal)
                    return self.fail("expected the symbol name as a string literal: '@extern(LIB, \"sym\")'");
            }
        }
        if (wants_symbol and self.tokens.tag(self.tok) == .string_literal) {
            const raw = self.tokens.slice(self.tok);
            out.name = raw[1 .. raw.len - 1];
            self.advance();
        }
        if (self.tokens.tag(self.tok) != .r_paren) return self.fail(switch (args) {
            .lib_and_symbol => if (is_extern)
                "'@extern' takes an optional library and an optional symbol name: '@extern()', '@extern(LIB)', '@extern(\"sym\")' or '@extern(LIB, \"sym\")'"
            else
                "'@export' takes an optional symbol name: '@export()' or '@export(\"sym\")'",
            .lib => if (is_extern)
                "a struct's '@extern' takes an optional library: '@extern()' or '@extern(LIB)'"
            else
                "a struct's '@export' takes no argument: '@export()'",
            .none => if (is_extern)
                "a runtime class's '@extern' takes no argument: '@extern()'"
            else
                "a runtime class's '@export' takes no argument: '@export()'",
        });
        self.advance();
        return out;
    }

    fn assignmentInfo(tag: Tag) ?ast.Assignment.Op {
        return switch (tag) {
            .equal => .assign,
            .plus_equal => .add_assign,
            .minus_equal => .sub_assign,
            .star_equal => .mul_assign,
            .slash_equal => .div_assign,
            .percent_equal => .mod_assign,
            .ampersand_equal => .and_assign,
            .pipe_equal => .or_assign,
            .caret_equal => .xor_assign,
            .less_less_equal => .shl_assign,
            .greater_greater_equal => .shr_assign,
            .int_literal,
            .float_literal,
            .string_literal,
            .raw_string_literal,
            .multiline_string_literal,
            .char_literal,
            .identifier,
            .at_identifier,
            .kw_if,
            .kw_else,
            .kw_then,
            .kw_true,
            .kw_false,
            .kw_enum,
            .kw_error,
            .kw_raise,
            .kw_try,
            .kw_catch,
            .kw_match,
            .kw_case,
            .kw_break,
            .kw_continue,
            .kw_while,
            .kw_for,
            .kw_return,
            .kw_defer,
            .kw_f32,
            .kw_f64,
            .kw_struct,
            .kw_union,
            .kw_xx,
            .kw_and,
            .kw_or,
            .kw_Type,
            .kw_null,
            .kw_push,
            .kw_ufcs,
            .kw_in,
            .kw_is,
            .kw_impl,
            .kw_Self,
            .kw_inline,
            .kw_asm,
            .kw_as,
            .kw_private,
            .kw_scope,
            .colon,
            .colon_colon,
            .colon_equal,
            .semicolon,
            .comma,
            .dot,
            .dot_dot,
            .dot_dot_dot,
            .dot_dot_eq,
            .dot_dot_lt,
            .lt_dot_dot,
            .lt_dot_dot_eq,
            .lt_dot_dot_lt,
            .eq_dot_dot,
            .eq_dot_dot_eq,
            .eq_dot_dot_lt,
            .dollar,
            .plus,
            .minus,
            .star,
            .slash,
            .equal_equal,
            .bang,
            .bang_equal,
            .less,
            .less_equal,
            .greater,
            .greater_equal,
            .percent,
            .ampersand,
            .pipe,
            .caret,
            .question,
            .question_question,
            .question_dot,
            .question_bang,
            .tilde,
            .less_less,
            .greater_greater,
            .l_paren,
            .r_paren,
            .l_brace,
            .r_brace,
            .l_bracket,
            .r_bracket,
            .underscore_l_brace,
            .arrow,
            .fat_arrow,
            .at_run,
            .at_import,
            .at_insert,
            .at_library,
            .at_framework,
            .at_include,
            .at_source,
            .at_define,
            .at_flags,
            .at_get,
            .at_set,
            .at_context_extend,
            .at_intrinsic,
            .at_cpu_require,
            .at_cpu_enable,
            .at_cpu_has,
            .at_abi,
            .at_extern,
            .at_export,
            .at_align,
            .at_section,
            .triple_minus,
            .minus_minus,
            .eof,
            .invalid,
            => null,
        };
    }

    fn parseMultiAssign(self: *Parser, first_target: *Node, start: u32) !*Node {
        var targets = std.ArrayList(*Node).empty;
        try targets.append(self.allocator, first_target);

        // Consume remaining targets separated by commas
        while (self.tokens.tag(self.tok) == .comma) {
            self.advance();
            const target = try self.parseExpr();
            try targets.append(self.allocator, target);
        }

        // Destructuring declaration: a, b := expr;
        if (self.tokens.tag(self.tok) == .colon_equal) {
            self.advance();
            // All targets must be plain identifiers
            var names = std.ArrayList([]const u8).empty;
            var name_spans = std.ArrayList(ast.Span).empty;
            var name_is_raw = std.ArrayList(bool).empty;
            for (targets.items) |target| {
                if (target.data != .identifier) {
                    return self.fail("destructuring targets must be identifiers");
                }
                try names.append(self.allocator, target.data.identifier.name);
                try name_spans.append(self.allocator, target.span);
                try name_is_raw.append(self.allocator, target.data.identifier.is_raw);
            }
            const value = try self.parseExpr();
            try self.endDeclaration(value);
            return try self.createNode(start, .{ .destructure_decl = .{
                .names = try names.toOwnedSlice(self.allocator),
                .name_spans = try name_spans.toOwnedSlice(self.allocator),
                .name_is_raw = try name_is_raw.toOwnedSlice(self.allocator),
                .value = value,
            } });
        }

        // Multi-target assignment: only plain '=' is allowed
        if (self.tokens.tag(self.tok) != .equal) {
            return self.fail("multi-target assignment requires '=' or ':='");
        }
        self.advance();

        // Parse RHS values separated by commas
        var values = std.ArrayList(*Node).empty;
        const first_val = try self.parseExpr();
        try values.append(self.allocator, first_val);
        while (self.tokens.tag(self.tok) == .comma) {
            self.advance();
            const val = try self.parseExpr();
            try values.append(self.allocator, val);
        }

        if (targets.items.len != values.items.len) {
            return self.fail("multi-target assignment: target count does not match value count");
        }

        try self.expectStatementEnd();

        return try self.createNode(start, .{ .multi_assign = .{
            .targets = try targets.toOwnedSlice(self.allocator),
            .values = try values.toOwnedSlice(self.allocator),
        } });
    }

    const Prec = struct {
        const none: u8 = 0;
        const logical_or: u8 = 1; // or
        const logical_and: u8 = 2; // and
        const comparison: u8 = 3; // == != < <= > >= in is
        const bit_or: u8 = 4; // |
        const bit_xor: u8 = 5; // ^
        const bit_and: u8 = 6; // &
        const shift: u8 = 7; // << >>
        const additive: u8 = 8; // + -
        const multiplicative: u8 = 9; // * / %
        const null_coalesce: u8 = 10; // ??
        const catch_op: u8 = 11; // catch
        const cast: u8 = 12; // as as?
    };

    const BinaryInfo = struct { prec: u8, op: ast.BinaryOp.Op, comparison: bool };

    /// One lookup per infix token: precedence tier, AST operator, and whether
    /// the token joins a comparison chain (`in` and `is` share the tier but
    /// never chain).
    fn binaryInfo(tag: Tag) ?BinaryInfo {
        return switch (tag) {
            .kw_or => .{ .prec = Prec.logical_or, .op = .or_op, .comparison = false },
            .kw_and => .{ .prec = Prec.logical_and, .op = .and_op, .comparison = false },
            .pipe => .{ .prec = Prec.bit_or, .op = .bit_or, .comparison = false },
            .caret => .{ .prec = Prec.bit_xor, .op = .bit_xor, .comparison = false },
            .ampersand => .{ .prec = Prec.bit_and, .op = .bit_and, .comparison = false },
            .equal_equal => .{ .prec = Prec.comparison, .op = .eq, .comparison = true },
            .bang_equal => .{ .prec = Prec.comparison, .op = .neq, .comparison = true },
            .less => .{ .prec = Prec.comparison, .op = .lt, .comparison = true },
            .less_equal => .{ .prec = Prec.comparison, .op = .lte, .comparison = true },
            .greater => .{ .prec = Prec.comparison, .op = .gt, .comparison = true },
            .greater_equal => .{ .prec = Prec.comparison, .op = .gte, .comparison = true },
            .kw_in => .{ .prec = Prec.comparison, .op = .in_op, .comparison = false },
            .kw_is => .{ .prec = Prec.comparison, .op = .is_op, .comparison = false },
            .less_less => .{ .prec = Prec.shift, .op = .shl, .comparison = false },
            .greater_greater => .{ .prec = Prec.shift, .op = .shr, .comparison = false },
            .plus => .{ .prec = Prec.additive, .op = .add, .comparison = false },
            .minus => .{ .prec = Prec.additive, .op = .sub, .comparison = false },
            .star => .{ .prec = Prec.multiplicative, .op = .mul, .comparison = false },
            .slash => .{ .prec = Prec.multiplicative, .op = .div, .comparison = false },
            .percent => .{ .prec = Prec.multiplicative, .op = .mod, .comparison = false },
            .int_literal,
            .float_literal,
            .string_literal,
            .raw_string_literal,
            .multiline_string_literal,
            .char_literal,
            .identifier,
            .at_identifier,
            .kw_if,
            .kw_else,
            .kw_then,
            .kw_true,
            .kw_false,
            .kw_enum,
            .kw_error,
            .kw_raise,
            .kw_try,
            .kw_catch,
            .kw_match,
            .kw_case,
            .kw_break,
            .kw_continue,
            .kw_while,
            .kw_for,
            .kw_return,
            .kw_defer,
            .kw_f32,
            .kw_f64,
            .kw_struct,
            .kw_union,
            .kw_xx,
            .kw_Type,
            .kw_null,
            .kw_push,
            .kw_ufcs,
            .kw_impl,
            .kw_Self,
            .kw_inline,
            .kw_asm,
            .kw_as,
            .kw_private,
            .kw_scope,
            .colon,
            .colon_colon,
            .colon_equal,
            .semicolon,
            .comma,
            .dot,
            .dot_dot,
            .dot_dot_dot,
            .dot_dot_eq,
            .dot_dot_lt,
            .lt_dot_dot,
            .lt_dot_dot_eq,
            .lt_dot_dot_lt,
            .eq_dot_dot,
            .eq_dot_dot_eq,
            .eq_dot_dot_lt,
            .dollar,
            .equal,
            .bang,
            .plus_equal,
            .minus_equal,
            .star_equal,
            .slash_equal,
            .percent_equal,
            .ampersand_equal,
            .pipe_equal,
            .caret_equal,
            .question,
            .question_question,
            .question_dot,
            .question_bang,
            .tilde,
            .less_less_equal,
            .greater_greater_equal,
            .l_paren,
            .r_paren,
            .l_brace,
            .r_brace,
            .l_bracket,
            .r_bracket,
            .underscore_l_brace,
            .arrow,
            .fat_arrow,
            .at_run,
            .at_import,
            .at_insert,
            .at_library,
            .at_framework,
            .at_include,
            .at_source,
            .at_define,
            .at_flags,
            .at_get,
            .at_set,
            .at_context_extend,
            .at_intrinsic,
            .at_cpu_require,
            .at_cpu_enable,
            .at_cpu_has,
            .at_abi,
            .at_extern,
            .at_export,
            .at_align,
            .at_section,
            .triple_minus,
            .minus_minus,
            .eof,
            .invalid,
            => null,
        };
    }

    fn isComparisonOp(op: ast.BinaryOp.Op) bool {
        return switch (op) {
            .lt, .lte, .gt, .gte, .eq, .neq => true,
            else => false,
        };
    }

    fn atComparison(self: *const Parser) bool {
        const info = binaryInfo(self.tokens.tag(self.tok)) orelse return false;
        return info.comparison;
    }

    /// The head shapes a separator-dot `Type.{…}` could have been written for,
    /// which get the fix-it to the compact spelling rather than the generic
    /// message.
    fn isNamedAggregatePrefix(expr: *const Node) bool {
        return switch (expr.data) {
            // Enum/variant heads (`.key{…}`, `Ev.key{…}`) share the compact
            // aggregate body; contextual `.{…}` still starts with a leading dot alone.
            .identifier, .field_access, .parameterized_type_expr, .call, .type_expr, .tuple_type_expr, .array_type_expr, .enum_literal => true,
            else => false,
        };
    }

    /// Whether the brace group at the cursor opens as a field list —
    /// `name = …` or comma-separated elements — rather than as statements.
    /// An empty group is statements: `v.{}` yields `v`.
    fn braceOpensAsFieldList(self: *Parser) bool {
        const first = self.tokens.next(self.tok);
        if (self.tokens.tag(first) == .identifier and self.tokens.tag(self.tokens.next(first)) == .equal) return true;
        const shape = self.scanBraceShape();
        return shape.comma and !shape.semi;
    }

    fn braceIsEmpty(self: *Parser) bool {
        if (self.tokens.tag(self.tok) != .l_brace) return false;
        return self.tokens.tag(self.tokens.next(self.tok)) == .r_brace;
    }

    /// The markers a brace group carries at its OWN top level — what tells a
    /// construction body (field inits, element commas) from a `push` body.
    const BraceShape = struct {
        saw_token: bool = false,
        semi: bool = false,
        stmt_kw: bool = false,
        comma: bool = false,
        field_eq: bool = false,
        colon_eq: bool = false,
    };

    /// Scan the brace group at `current` on a throwaway lexer. Nesting counts
    /// parens and brackets alongside braces, so the `,` separating call
    /// arguments, the `=` naming one, and anything else inside a nested group
    /// belongs to that group rather than to the brace body.
    fn scanBraceShape(self: *Parser) BraceShape {
        var shape = BraceShape{};
        var i = self.tokens.next(self.tok);
        var depth: u32 = 1;
        var prev_was_name = false;
        while (true) : (i = self.tokens.next(i)) {
            const t = self.tokens.tag(i);
            if (t == .eof) break;
            if (t == .r_brace) {
                depth -= 1;
                if (depth == 0) break;
            }
            shape.saw_token = true;
            const top = depth == 1;
            var names = false;
            switch (t) {
                .l_brace, .l_paren, .l_bracket => depth += 1,
                .r_paren, .r_bracket => if (depth > 1) {
                    depth -= 1;
                },
                .semicolon => shape.semi = shape.semi or top,
                .comma => shape.comma = shape.comma or top,
                // `bound := …` is a statement, never a field init.
                .colon_equal => shape.colon_eq = shape.colon_eq or top,
                .equal => shape.field_eq = shape.field_eq or (top and prev_was_name),
                .kw_return,
                .kw_break,
                .kw_continue,
                .kw_defer,
                .kw_raise,
                .kw_if,
                .kw_match,
                .kw_for,
                .kw_while,
                .kw_push,
                => shape.stmt_kw = shape.stmt_kw or top,
                // A field label is an identifier; a bare keyword heads a statement.
                .identifier => names = top,
                else => {},
            }
            prev_was_name = names;
        }
        return shape;
    }

    /// Peek whether the brace group at `current` is construction-shaped (fields
    /// / commas / empty) vs statement-shaped (`;`, `:=`, statement keywords).
    fn braceLooksLikeAggregateBody(self: *Parser) bool {
        if (self.tokens.tag(self.tok) != .l_brace) return false;
        const shape = self.scanBraceShape();
        if (!shape.saw_token) return true; // empty `{}` is aggregate-shaped
        if (shape.semi or shape.stmt_kw or shape.colon_eq) return false;
        return shape.field_eq or shape.comma;
    }

    /// Separator-dot `Type.{…}` is invalid. Point at the `.` and offer the
    /// compact `Type{…}` spelling.
    fn failNamedAggregateDot(self: *Parser) error{ParseError} {
        // The cursor is on `{`; the separator `.` is the token before it.
        const sep_end = self.tokens.end(self.tokens.prev(self.tok));
        const dot_start = if (sep_end > 0) sep_end - 1 else self.tokens.start(self.tok);
        const dot_end = sep_end;
        const msg = named_aggregate_dot_msg;
        self.err_msg = msg;
        self.err_offset = dot_start;
        self.err_end = self.tokens.end(self.tok);
        if (self.diagnostics) |diags| {
            const id = diags.addId(.err, msg, .{ .start = dot_start, .end = dot_end });
            // Rebuild the current line with the separator dot removed as fix-it.
            // Help span covers the `.{` region so carets sit on the edit.
            const line = errors.lineAt(self.tokens.source, dot_start);
            var line_start: u32 = dot_start;
            while (line_start > 0 and self.tokens.source[line_start - 1] != '\n') : (line_start -= 1) {}
            const rel_dot = dot_start - line_start;
            var fix_buf: std.ArrayList(u8) = .empty;
            defer fix_buf.deinit(self.allocator);
            if (rel_dot < line.len and line[rel_dot] == '.') {
                fix_buf.appendSlice(self.allocator, line[0..rel_dot]) catch {};
                fix_buf.appendSlice(self.allocator, line[rel_dot + 1 ..]) catch {};
                const fix = fix_buf.toOwnedSlice(self.allocator) catch null;
                diags.addHelp(id, .{ .start = dot_start, .end = self.tokens.end(self.tok) }, "write the type, then '{'", fix);
            } else {
                diags.addHelp(id, null, "write `Type{...}` — remove the separator dot", null);
            }
        }
        return error.ParseError;
    }

    /// Peek at the next token's tag without consuming.
    fn peekNext(self: *Parser) Tag {
        return self.tokens.tag(self.tokens.next(self.tok));
    }

    /// With `current` on `(`: the tag of the token right after the matching
    /// `)`, scanning a throwaway copy of the lexer. Only parens are counted —
    /// they must balance lexically regardless of what nests inside.
    fn tagAfterParenGroup(self: *Parser) Tag {
        const close = self.tokens.scanBalanced(self.tok, .l_paren, .r_paren) orelse return .eof;
        return self.tokens.tag(self.tokens.next(close));
    }

    /// With `current` on the token after `for`: whether the header opens with
    /// a capture list — `('*')? name (':' type)?` over commas, closed by `in`.
    fn forHeaderOpensWithCaptures(self: *Parser) bool {
        var idx = self.tok;
        while (true) {
            if (self.tokens.tag(idx) == .star) idx = self.tokens.next(idx);
            if (self.tokens.tag(idx) != .identifier) return false;
            idx = self.tokens.next(idx);
            if (self.tokens.tag(idx) == .colon) {
                idx = self.tokens.next(idx);
                idx = self.skipCaptureTypeTokens(idx) orelse return false;
            }
            switch (self.tokens.tag(idx)) {
                .kw_in => return true,
                .comma => idx = self.tokens.next(idx),
                else => return false,
            }
        }
    }

    /// From the first token of a capture's type annotation: the index of the
    /// `,` or `in` that closes it. A type argument list carries its own commas
    /// (`Map(K, V)`), so only depth-0 ones separate captures. A brace group
    /// (`struct { … }`) belongs to the type and is skipped balanced. Null when
    /// the header ends first — the `:` is then not an annotation.
    fn skipCaptureTypeTokens(self: *Parser, from: Index) ?Index {
        var idx = from;
        var depth: u32 = 0;
        while (true) {
            switch (self.tokens.tag(idx)) {
                .l_paren, .l_bracket => depth += 1,
                .r_paren, .r_bracket => {
                    if (depth == 0) return null;
                    depth -= 1;
                },
                .comma, .kw_in => if (depth == 0) return idx,
                .l_brace => {
                    const close = self.tokens.scanBalanced(idx, .l_brace, .r_brace) orelse return null;
                    idx = self.tokens.next(close);
                    continue;
                },
                .r_brace, .fat_arrow, .semicolon, .eof => return null,
                else => {},
            }
            idx = self.tokens.next(idx);
        }
    }

    const RangeTokenInfo = struct {
        start_exclusive: bool,
        end_inclusive: bool,
        /// True when the lexeme carries an explicit end marker (`=` / `<`
        /// after the dots) — the end expression is then mandatory.
        end_marked: bool,
    };

    /// Range lexemes: each side of `..` takes an optional bound marker, `=`
    /// inclusive / `<` exclusive, defaulting to start-inclusive,
    /// end-exclusive (`a..b` ≡ `a=..<b`).
    fn rangeTokenInfo(tag: Tag) ?RangeTokenInfo {
        return switch (tag) {
            .dot_dot => .{ .start_exclusive = false, .end_inclusive = false, .end_marked = false },
            .dot_dot_eq => .{ .start_exclusive = false, .end_inclusive = true, .end_marked = true },
            .dot_dot_lt => .{ .start_exclusive = false, .end_inclusive = false, .end_marked = true },
            .lt_dot_dot => .{ .start_exclusive = true, .end_inclusive = false, .end_marked = false },
            .lt_dot_dot_eq => .{ .start_exclusive = true, .end_inclusive = true, .end_marked = true },
            .lt_dot_dot_lt => .{ .start_exclusive = true, .end_inclusive = false, .end_marked = true },
            .eq_dot_dot => .{ .start_exclusive = false, .end_inclusive = false, .end_marked = false },
            .eq_dot_dot_eq => .{ .start_exclusive = false, .end_inclusive = true, .end_marked = true },
            .eq_dot_dot_lt => .{ .start_exclusive = false, .end_inclusive = false, .end_marked = true },
            else => null,
        };
    }

    fn advance(self: *Parser) void {
        self.tok = self.tokens.next(self.tok);
    }

    /// The terminator of a statement or of a declaration written in statement
    /// or top-level position: the written `;`, or the end of the file — there is
    /// no next statement for the last one to run into.
    fn expectStatementEnd(self: *Parser) !void {
        if (self.tokens.tag(self.tok) == .semicolon) {
            self.advance();
            return;
        }
        if (self.tokens.tag(self.tok) == .eof) return;
        try self.expect(.semicolon);
    }

    /// `;` separates struct and union members. The last member before `}` may
    /// omit it; a trailing `;` before `}` is consumed when present.
    fn expectMemberSemicolon(self: *Parser) !void {
        if (self.tokens.tag(self.tok) == .semicolon) {
            self.advance();
            return;
        }
        if (self.tokens.tag(self.tok) == .r_brace) return;
        try self.expect(.semicolon);
    }

    /// `else` followed by `:` heads a `match`'s default arm; every other
    /// `else` chains the enclosing `if`. One token of lookahead is the whole
    /// disambiguation.
    fn atMatchDefaultArm(self: *const Parser) bool {
        if (self.tokens.tag(self.tok) != .kw_else) return false;
        return self.tokens.tag(self.tokens.next(self.tok)) == .colon;
    }

    /// True at an `else` that chains the enclosing `if` — every `else` but a
    /// `match` default-arm head.
    fn atChainingElse(self: *const Parser) bool {
        return self.tokens.tag(self.tok) == .kw_else and !self.atMatchDefaultArm();
    }

    /// True where the statement or declaration could end right here — at its
    /// written `;`, or at the end of the file. The query form of
    /// `expectStatementEnd`, which consumes. A construct parser asks it before
    /// an optional slot a completed form would not have.
    fn atStatementEnd(self: *const Parser) bool {
        return self.tokens.tag(self.tok) == .semicolon or self.tokens.tag(self.tok) == .eof;
    }

    fn expect(self: *Parser, tag: Tag) !void {
        if (self.tokens.tag(self.tok) != tag) {
            const expected = tag.lexeme() orelse @tagName(tag);
            return self.failFmt("expected '{s}'", .{expected});
        }
        self.advance();
    }

    fn failFmt(self: *Parser, comptime fmt: []const u8, args: anytype) error{ParseError} {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch return error.ParseError;
        return self.fail(msg);
    }

    /// Reject a control-flow exit `kw` (e.g. "return") inside a `defer` body:
    /// cleanup runs while the block/function is already exiting, so there is
    /// nothing to propagate or transfer to. The ban is transitive through nested
    /// `catch` bodies and loops, but NOT through a nested closure or
    /// trailing-block body — those are their own function boundary.
    fn rejectInCleanup(self: *Parser, comptime kw: []const u8) error{ParseError}!void {
        if (self.in_defer_body) {
            return self.fail("`" ++ kw ++ "` is not allowed inside a `defer` body — cleanup runs while the function is already exiting, so there is nothing to transfer control to");
        }
    }

    /// Detect the base of an integer-literal token (`0x`/`0o`/`0b` prefixes),
    /// strip the 2-char prefix and ALL `_` visual separators into a scratch
    /// buffer, then parse the remaining digits as a full-range `u64`. Returns
    /// null on overflow / invalid digits (the caller emits its own diagnostic).
    /// A literal may exceed 64 chars once separators + leading zeros are counted,
    /// so the scratch buffer is heap-allocated via `self.allocator`, not a fixed
    /// stack array.
    fn parseIntLiteralText(self: *Parser, text: []const u8) ?u64 {
        const base: u8 = if (text.len > 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X'))
            16
        else if (text.len > 2 and text[0] == '0' and (text[1] == 'o' or text[1] == 'O'))
            8
        else if (text.len > 2 and text[0] == '0' and (text[1] == 'b' or text[1] == 'B'))
            2
        else
            10;
        const digits = if (base != 10) text[2..] else text;
        const stripped = self.stripSeparators(digits) catch return null;
        defer self.allocator.free(stripped);
        return std.fmt.parseInt(u64, stripped, base) catch null;
    }

    /// The content of a `\\` literal: each line's text after its `\\`, joined
    /// with `\n`.
    fn joinRawLines(self: *Parser, text: []const u8) ![]u8 {
        const buf = try self.allocator.alloc(u8, text.len);
        var n: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) {
                buf[n] = '\n';
                n += 1;
            }
            first = false;
            const body = std.mem.trimStart(u8, line, " \t")[2..];
            @memcpy(buf[n..][0..body.len], body);
            n += body.len;
        }
        return buf[0..n];
    }

    /// Copy `text` into a freshly-allocated buffer with every `_` removed.
    /// Caller owns the returned slice (`self.allocator.free`).
    fn stripSeparators(self: *Parser, text: []const u8) ![]u8 {
        const buf = try self.allocator.alloc(u8, text.len - std.mem.countScalar(u8, text, '_'));
        var n: usize = 0;
        for (text) |c| {
            if (c == '_') continue;
            buf[n] = c;
            n += 1;
        }
        return buf;
    }

    /// After a `.` in member / enum-literal / variant position, a reserved
    /// keyword (`enum`, `struct`, `union`, `error`, …) is unambiguously the
    /// member NAME — the leading dot rules out the keyword reading, so no
    /// backtick escape is needed (`x.enum`, `.enum(p)`, `case .enum:`).
    /// Returns the token text with its backtick raw escape and advances when
    /// `current` is an identifier OR an identifier-shaped keyword; null
    /// otherwise (a real syntax error there, left for the caller to report).
    fn dotMember(self: *Parser) ?Member {
        const tok = self.tok;
        if (self.tokens.tag(tok) == .identifier or self.tokens.tag(tok).isKeyword()) {
            self.advance();
            return .{ .name = self.tokens.slice(tok), .is_raw = self.tokens.flagsOf(tok).is_raw };
        }
        return null;
    }

    /// A token usable as a MEMBER name in declaration position (struct
    /// field/method/const, protocol method, impl method): identifiers,
    /// and every keyword except `inline` — declaration
    /// position holds only declarations, access is dot-disambiguated.
    fn isMemberDeclName(self: *Parser) bool {
        if (self.tokens.tag(self.tok) == .identifier) return true;
        if (self.tokens.tag(self.tok) == .kw_inline) return false;
        return self.tokens.tag(self.tok).isKeyword();
    }

    /// Member-name reject: `inline` (the one excluded keyword) gets its
    /// targeted escape-hint; anything else the site's own message.
    fn failMemberDeclName(self: *Parser, msg: []const u8) error{ParseError} {
        if (self.tokens.tag(self.tok) == .kw_inline) {
            return self.fail("'inline' cannot name a member bare — escape it with a backtick (`inline) or rename");
        }
        return self.fail(msg);
    }

    fn fail(self: *Parser, msg: []const u8) error{ParseError} {
        self.err_msg = msg;
        self.err_offset = self.tokens.start(self.tok);
        self.err_end = self.tokens.end(self.tok);
        if (self.diagnostics) |diags| {
            diags.add(.err, msg, .{ .start = self.tokens.start(self.tok), .end = self.tokens.end(self.tok) });
        }
        return error.ParseError;
    }

    /// Like `fail`, but pins the diagnostic to an explicit source span rather
    /// than the current token — used when the offending token has already been
    /// consumed (e.g. a lookahead committed past it before the reject decision).
    fn failAt(self: *Parser, loc: anytype, msg: []const u8) error{ParseError} {
        self.err_msg = msg;
        self.err_offset = loc.start;
        self.err_end = loc.end;
        if (self.diagnostics) |diags| {
            diags.add(.err, msg, .{ .start = loc.start, .end = loc.end });
        }
        return error.ParseError;
    }
};

test "parse minimal main" {
    const source = "main :: () { 42; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    try std.testing.expect(root.data == .root);
    try std.testing.expectEqual(@as(usize, 1), root.data.root.decls.len);
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .fn_decl);
    try std.testing.expectEqualStrings("main", decl.data.fn_decl.name);
    const body = decl.data.fn_decl.body;
    try std.testing.expect(body.data == .block);
    try std.testing.expectEqual(@as(usize, 1), body.data.block.stmts.len);
    try std.testing.expect(body.data.block.stmts[0].data == .int_literal);
    try std.testing.expectEqual(@as(i64, 42), body.data.block.stmts[0].data.int_literal.value);
}

test "extern/export AST fields default to absent (unconsumed)" {
    // FnDecl.extern_export defaults to .none on a normally-parsed function;
    // the fn-decl path does not consume the modifier.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () {}");
    const root = try parser.parse();
    const fd = root.data.root.decls[0].data.fn_decl;
    try std.testing.expectEqual(ast.ExternExportModifier.none, fd.extern_export);

    // VarDecl.is_extern / extern_name default to absent (no var-decl path
    // consumes them). A struct literal locks field presence +
    // defaults without depending on a top-level var form.
    const vd: ast.VarDecl = .{
        .name = "g",
        .name_span = .{ .start = 0, .end = 0 },
        .type_annotation = null,
        .value = null,
    };
    try std.testing.expect(!vd.is_extern);
    try std.testing.expect(vd.extern_name == null);
}

test "block value: trailing expr without `;` produces a value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> i32 { 42 }");
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    try std.testing.expect(body.data.block.produces_value);
}

test "block value: a trailing `;` leaves the value untouched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> i32 { 42; }");
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    try std.testing.expect(body.data.block.produces_value);
}

test "block value: a declaration tail leaves the block value-less" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () -> i32 { n := 42; }");
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    try std.testing.expect(!body.data.block.produces_value);
}

test "block value: an arm's written `;` still leaves the arm producing a value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: (n: i32) -> i32 { match n { case 1: 5; else: 0; } }");
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    // Function body's trailing match has no `;` → the body is a value.
    try std.testing.expect(body.data.block.produces_value);
    const match = body.data.block.stmts[0];
    try std.testing.expect(match.data == .match_expr);
    // Each arm body ends with a written `;` and still produces its value.
    for (match.data.match_expr.arms) |arm| {
        try std.testing.expect(arm.body.data.block.produces_value);
    }
}

test "parse @run const binding" {
    const source = "x :: @run compute(5);";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 1), root.data.root.decls.len);
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .const_decl);
    try std.testing.expectEqualStrings("x", decl.data.const_decl.name);
    try std.testing.expect(decl.data.const_decl.value.data == .comptime_expr);
    // inner expr is a call
    try std.testing.expect(decl.data.const_decl.value.data.comptime_expr.expr.data == .call);
}

test "parse top-level @run" {
    const source = "@run main();";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 1), root.data.root.decls.len);
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .comptime_expr);
    // inner expr is a call
    try std.testing.expect(decl.data.comptime_expr.expr.data == .call);
}

test "parse flat import" {
    const source = "@import \"modules/std/math.sx\";";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 1), root.data.root.decls.len);
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .import_decl);
    try std.testing.expectEqualStrings("modules/std/math.sx", decl.data.import_decl.path);
    try std.testing.expect(decl.data.import_decl.name == null);
}

test "parse namespaced import" {
    const source = "std :: @import \"modules/std/std.sx\";";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 1), root.data.root.decls.len);
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .import_decl);
    try std.testing.expectEqualStrings("modules/std/std.sx", decl.data.import_decl.path);
    try std.testing.expectEqualStrings("std", decl.data.import_decl.name.?);
}

test "parse library declaration" {
    const source = "rl :: @library \"raylib\";";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 1), root.data.root.decls.len);
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .library_decl);
    try std.testing.expectEqualStrings("raylib", decl.data.library_decl.lib_name);
    try std.testing.expectEqualStrings("rl", decl.data.library_decl.name);
}

test "parse void function with builtin body" {
    const source = "@foo :: () -> void;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 1), root.data.root.decls.len);
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .fn_decl);
    try std.testing.expectEqualStrings("@foo", decl.data.fn_decl.name);
    try std.testing.expect(decl.data.fn_decl.body.data == .intrinsic_expr);
}

test "a bodyless member of an `@`-rooted scope, nested scopes included, is a compiler-owned function" {
    const source =
        \\@comptime :: scope {
        \\    active :: () -> bool @get;
        \\    fs :: scope {
        \\        close :: (handle: i64) -> !OpErr;
        \\    }
        \\}
        \\geo :: scope {
        \\    Map :: (x: i64) -> i64;
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const at_scope = root.data.root.decls[0].data.scope_decl;
    try std.testing.expectEqualStrings("@comptime", at_scope.name);
    const active = at_scope.decls[0].data.fn_decl;
    try std.testing.expectEqualStrings("active", active.name);
    try std.testing.expect(active.is_get);
    try std.testing.expect(active.body.data == .intrinsic_expr);
    const close = at_scope.decls[1].data.scope_decl.decls[0].data.fn_decl;
    try std.testing.expectEqualStrings("close", close.name);
    try std.testing.expect(close.body.data == .intrinsic_expr);
    // Outside an `@`-rooted scope the same shape is a function type alias.
    try std.testing.expect(root.data.root.decls[1].data.scope_decl.decls[0].data == .const_decl);
}

test "a flat dotted `@comptime` declaration does not parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "@comptime.malloc :: (size: i64, align: i64) -> *void;");
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "an '@get' compiler-owned function takes no parameter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "@comptime :: scope { active :: (x: i64) -> bool @get; }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "parse void function with extern import" {
    // An `@extern(LIB)` fn import builds an empty-block body +
    // extern_export = .extern_ + extern_lib.
    const source = "InitWindow :: (width: i32, height: i32, title: *u8) -> void @extern(rl);";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 1), root.data.root.decls.len);
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .fn_decl);
    try std.testing.expectEqualStrings("InitWindow", decl.data.fn_decl.name);
    try std.testing.expectEqual(ast.ExternExportModifier.extern_, decl.data.fn_decl.extern_export);
    try std.testing.expectEqualStrings("rl", decl.data.fn_decl.extern_lib.?);
    try std.testing.expect(decl.data.fn_decl.body.data == .block);
    try std.testing.expectEqual(@as(usize, 0), decl.data.fn_decl.body.data.block.stmts.len);
    try std.testing.expectEqual(@as(usize, 3), decl.data.fn_decl.params.len);
}

test "parse void function with arrow body" {
    const source = "foo :: () => 42;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 1), root.data.root.decls.len);
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .fn_decl);
    try std.testing.expectEqualStrings("foo", decl.data.fn_decl.name);
    try std.testing.expect(decl.data.fn_decl.is_arrow);
    // Arrow bodies are wrapped in a block; the expression is the sole stmt.
    const body = decl.data.fn_decl.body;
    try std.testing.expect(body.data == .block);
    try std.testing.expectEqual(@as(usize, 1), body.data.block.stmts.len);
    try std.testing.expect(body.data.block.stmts[0].data == .int_literal);
    try std.testing.expectEqual(@as(i64, 42), body.data.block.stmts[0].data.int_literal.value);
}

test "parse hex and binary literals" {
    const source = "main :: () { 0xFF; 0b1010; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    try std.testing.expectEqual(@as(usize, 2), body.data.block.stmts.len);
    try std.testing.expectEqual(@as(i64, 255), body.data.block.stmts[0].data.int_literal.value);
    try std.testing.expectEqual(@as(i64, 10), body.data.block.stmts[1].data.int_literal.value);
}

test "parse array type with identifier length" {
    const source = "foo :: (arr: [N]f32) => arr;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .fn_decl);
    const param_type = decl.data.fn_decl.params[0].type_expr;
    try std.testing.expect(param_type.data == .array_type_expr);
    // length is an identifier "N", not an int literal
    try std.testing.expect(param_type.data.array_type_expr.length != null);
    try std.testing.expect(param_type.data.array_type_expr.length.?.data == .identifier);
    try std.testing.expectEqualStrings("N", param_type.data.array_type_expr.length.?.data.identifier.name);
    try std.testing.expect(param_type.data.array_type_expr.element_type.data == .type_expr);
}

test "parse inferred array length types and literals" {
    const source =
        \\main :: () {
        \\    a := [_]i32.[1, 2, 3];
        \\    b := [_:0]u8.['a', 'b'];
        \\    c := [_]Point{ .{ x = 1 }, .{ x = 2 } };
        \\    d := [_][3]i32.[ .[1, 2, 3], .[4, 5, 6] ];
        \\    e : [_]i32 = .[ ..a, 4 ];
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmts = root.data.root.decls[0].data.fn_decl.body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 5), stmts.len);

    const a_lit = stmts[0].data.var_decl.value.?.data.array_literal;
    try std.testing.expect(a_lit.type_expr != null);
    try std.testing.expect(a_lit.type_expr.?.data == .array_type_expr);
    try std.testing.expect(a_lit.type_expr.?.data.array_type_expr.length == null);
    try std.testing.expect(a_lit.type_expr.?.data.array_type_expr.sentinel == null);
    try std.testing.expectEqual(@as(usize, 3), a_lit.elements.len);

    const b_lit = stmts[1].data.var_decl.value.?.data.array_literal;
    const b_arr = b_lit.type_expr.?.data.array_type_expr;
    try std.testing.expect(b_arr.length == null);
    try std.testing.expectEqual(@as(?i64, 0), b_arr.sentinel);

    const c_jux = stmts[2].data.var_decl.value.?.data.juxtaposition;
    try std.testing.expect(c_jux.expr.data == .array_type_expr);
    try std.testing.expect(c_jux.expr.data.array_type_expr.length == null);
    try std.testing.expectEqual(@as(usize, 2), c_jux.block.data.block.stmts.len);

    const d_lit = stmts[3].data.var_decl.value.?.data.array_literal;
    const d_outer = d_lit.type_expr.?.data.array_type_expr;
    try std.testing.expect(d_outer.length == null);
    try std.testing.expect(d_outer.element_type.data == .array_type_expr);
    try std.testing.expect(d_outer.element_type.data.array_type_expr.length != null);

    const e_decl = stmts[4].data.var_decl;
    try std.testing.expect(e_decl.type_annotation != null);
    try std.testing.expect(e_decl.type_annotation.?.data == .array_type_expr);
    try std.testing.expect(e_decl.type_annotation.?.data.array_type_expr.length == null);
    const e_lit = e_decl.value.?.data.array_literal;
    try std.testing.expectEqual(@as(usize, 2), e_lit.elements.len);
    try std.testing.expect(e_lit.elements[0].data == .spread_expr);
}

test "parse fn decl with generic params" {
    const source = "f :: (x: $T) => x;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const decl = root.data.root.decls[0];
    // A named `::` arrow function is a fn_decl (carrying its own type params).
    try std.testing.expect(decl.data == .fn_decl);
    const fd = decl.data.fn_decl;
    try std.testing.expectEqual(@as(usize, 1), fd.params.len);
    try std.testing.expectEqualStrings("x", fd.params[0].name);
    try std.testing.expectEqual(@as(usize, 1), fd.type_params.len);
    try std.testing.expectEqualStrings("T", fd.type_params[0].name);
}

test "parse fn decl with return type" {
    const source = "f :: (x: i32) -> i32 => x;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .fn_decl);
    const fd = decl.data.fn_decl;
    try std.testing.expect(fd.return_type != null);
    try std.testing.expect(fd.return_type.?.data == .type_expr);
    try std.testing.expectEqualStrings("i32", fd.return_type.?.data.type_expr.name);
}

test "a closure literal is `|params| body`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { g := |x: i32| -> i32 x + 1; }");
    const root = try parser.parse();
    const decl = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const lam = decl.data.var_decl.value.?.data.lambda;
    try std.testing.expectEqual(@as(usize, 1), lam.params.len);
    try std.testing.expectEqualStrings("x", lam.params[0].name);
    try std.testing.expectEqualStrings("i32", lam.return_type.?.data.type_expr.name);
    try std.testing.expect(lam.body.data == .binary_op);
}

test "a pipe-parameter default is `|x: i64 = 1| x`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { g := |x: i64 = 1| x; }");
    const root = try parser.parse();
    const decl = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const lam = decl.data.var_decl.value.?.data.lambda;
    try std.testing.expectEqual(@as(usize, 1), lam.params.len);
    try std.testing.expectEqualStrings("x", lam.params[0].name);
    try std.testing.expect(lam.params[0].default_expr != null);
    try std.testing.expect(lam.params[0].default_expr.?.data == .int_literal);
    try std.testing.expectEqual(@as(i64, 1), lam.params[0].default_expr.?.data.int_literal.value);
    try std.testing.expect(lam.body.data == .identifier);
    try std.testing.expectEqualStrings("x", lam.body.data.identifier.name);
}

test "a parenthesized bitwise OR is a pipe-parameter default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { g := |x: i64 = (a | b)| x; }");
    const root = try parser.parse();
    const decl = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const lam = decl.data.var_decl.value.?.data.lambda;
    try std.testing.expect(lam.params[0].default_expr != null);
    const dflt = lam.params[0].default_expr.?.data.binary_op;
    try std.testing.expectEqual(ast.BinaryOp.Op.bit_or, dflt.op);
    try std.testing.expectEqualStrings("a", dflt.lhs.data.identifier.name);
    try std.testing.expectEqualStrings("b", dflt.rhs.data.identifier.name);
    try std.testing.expectEqualStrings("x", lam.body.data.identifier.name);
}

test "a pipe-parameter default may precede another parameter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { g := |x: i64 = 1, y: i64| x + y; }");
    const root = try parser.parse();
    const decl = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const lam = decl.data.var_decl.value.?.data.lambda;
    try std.testing.expectEqual(@as(usize, 2), lam.params.len);
    try std.testing.expect(lam.params[0].default_expr != null);
    try std.testing.expectEqual(@as(i64, 1), lam.params[0].default_expr.?.data.int_literal.value);
    try std.testing.expect(lam.params[1].default_expr == null);
    try std.testing.expectEqualStrings("y", lam.params[1].name);
    try std.testing.expect(lam.body.data == .binary_op);
    try std.testing.expectEqual(ast.BinaryOp.Op.add, lam.body.data.binary_op.op);
}

test "`||` is an empty parameter list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { g := || { h(); }; }");
    const root = try parser.parse();
    const decl = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const lam = decl.data.var_decl.value.?.data.lambda;
    try std.testing.expectEqual(@as(usize, 0), lam.params.len);
    try std.testing.expect(lam.body.data == .block);
}

test "`|` after a completed operand is bitwise OR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { m := a | b; }");
    const root = try parser.parse();
    const decl = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const bin = decl.data.var_decl.value.?.data.binary_op;
    try std.testing.expectEqual(ast.BinaryOp.Op.bit_or, bin.op);
}

/// Parses `f :: () { g := <literal>; }` and returns the bound lambda.
fn pipeLambda(arena: std.mem.Allocator, literal: []const u8) !ast.Lambda {
    const src = try std.fmt.allocPrintSentinel(arena, "f :: () {{ g := {s}; }}", .{literal}, 0);
    var parser = try Parser.init(arena, src);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    return stmt.data.var_decl.value.?.data.lambda;
}

fn expectBitOr(node: *const Node, lhs: []const u8, rhs: []const u8) !void {
    try std.testing.expectEqual(ast.BinaryOp.Op.bit_or, node.data.binary_op.op);
    try std.testing.expectEqualStrings(lhs, node.data.binary_op.lhs.data.identifier.name);
    try std.testing.expectEqualStrings(rhs, node.data.binary_op.rhs.data.identifier.name);
}

test "a `|` inside a call argument of a pipe-parameter default is bitwise OR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64 = mask(a | b)| x");
    const dflt = lam.params[0].default_expr.?;
    try expectBitOr(dflt.data.call.args[0], "a", "b");
    try std.testing.expectEqualStrings("x", lam.body.data.identifier.name);
}

test "a `|` inside an index of a pipe-parameter default is bitwise OR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64 = xs[a | b]| x");
    const dflt = lam.params[0].default_expr.?;
    try expectBitOr(dflt.data.index_expr.index, "a", "b");
    try std.testing.expectEqualStrings("x", lam.body.data.identifier.name);
}

test "a `|` inside a braced branch of a pipe-parameter default is bitwise OR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64 = if c { a | b } else { 0 }| x");
    const dflt = lam.params[0].default_expr.?;
    try std.testing.expect(!dflt.data.if_expr.is_inline);
    try expectBitOr(dflt.data.if_expr.then_branch.data.block.stmts[0], "a", "b");
    try std.testing.expectEqualStrings("x", lam.body.data.identifier.name);
}

test "a `|` inside an `if` condition of a pipe-parameter default is bitwise OR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64 = if a | b { 1 } else { 0 }| x");
    const dflt = lam.params[0].default_expr.?;
    try expectBitOr(dflt.data.if_expr.condition, "a", "b");
    try std.testing.expectEqualStrings("x", lam.body.data.identifier.name);
}

test "a pipe-parameter default descends the whole precedence spine" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const and_lam = try pipeLambda(arena.allocator(), "|x: i64 = a and b| x");
    try std.testing.expectEqual(ast.BinaryOp.Op.and_op, and_lam.params[0].default_expr.?.data.binary_op.op);

    const coalesce_lam = try pipeLambda(arena.allocator(), "|x: i64 = a ?? b| x");
    try std.testing.expect(coalesce_lam.params[0].default_expr.?.data == .null_coalesce);
}

test "the first `|` on a pipe-parameter default's own spine closes the list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64 = a | b| x");
    try std.testing.expectEqualStrings("a", lam.params[0].default_expr.?.data.identifier.name);
    try expectBitOr(lam.body, "b", "x");
}

test "a `|` after the type of an `is` default closes the list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: bool = a is i64| x");
    try std.testing.expectEqual(ast.BinaryOp.Op.is_op, lam.params[0].default_expr.?.data.binary_op.op);
    try std.testing.expectEqualStrings("x", lam.body.data.identifier.name);
}

test "an inline `if` is a pipe-parameter default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const then_lam = try pipeLambda(arena.allocator(), "|x: i64 = if c then 7| x");
    const then_if = then_lam.params[0].default_expr.?.data.if_expr;
    try std.testing.expect(then_if.is_inline);
    try std.testing.expectEqual(@as(i64, 7), then_if.then_branch.data.int_literal.value);
    try std.testing.expectEqualStrings("x", then_lam.body.data.identifier.name);

    const else_lam = try pipeLambda(arena.allocator(), "|x: i64 = if c then 1 else 7| x");
    const else_if = else_lam.params[0].default_expr.?.data.if_expr;
    try std.testing.expectEqual(@as(i64, 7), else_if.else_branch.?.data.int_literal.value);
    try std.testing.expectEqualStrings("x", else_lam.body.data.identifier.name);

    const closer_lam = try pipeLambda(arena.allocator(), "|x: i64 = if c then a | b| x");
    const closer_if = closer_lam.params[0].default_expr.?.data.if_expr;
    try std.testing.expectEqualStrings("a", closer_if.then_branch.data.identifier.name);
    try expectBitOr(closer_lam.body, "b", "x");
}

test "a `catch` body is a pipe-parameter default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64 = f() catch |e| 0| x");
    const caught = lam.params[0].default_expr.?.data.catch_expr;
    try std.testing.expectEqual(@as(i64, 0), caught.body.data.int_literal.value);
    try std.testing.expectEqualStrings("x", lam.body.data.identifier.name);
}

test "a `@run` and a `return` are pipe-parameter defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const run_lam = try pipeLambda(arena.allocator(), "|x: i64 = @run 13| x");
    const inner = run_lam.params[0].default_expr.?.data.comptime_expr.expr;
    try std.testing.expectEqual(@as(i64, 13), inner.data.int_literal.value);
    try std.testing.expectEqualStrings("x", run_lam.body.data.identifier.name);

    const ret_lam = try pipeLambda(arena.allocator(), "|x: i64 = return 1| x");
    const value = ret_lam.params[0].default_expr.?.data.return_expr.value.?;
    try std.testing.expectEqual(@as(i64, 1), value.data.int_literal.value);
    try std.testing.expectEqualStrings("x", ret_lam.body.data.identifier.name);
}

test "a closure literal is a pipe-parameter default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64 = |y: i64| y| 0");
    const inner = lam.params[0].default_expr.?.data.lambda;
    try std.testing.expectEqualStrings("y", inner.params[0].name);
    try std.testing.expectEqualStrings("y", inner.body.data.identifier.name);
    try std.testing.expectEqual(@as(i64, 0), lam.body.data.int_literal.value);
}

test "a nested pipe-parameter default closes against its own list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|f: C = |y: i64 = 1| y| f(1)");
    const inner = lam.params[0].default_expr.?.data.lambda;
    try std.testing.expectEqual(@as(i64, 1), inner.params[0].default_expr.?.data.int_literal.value);
    try std.testing.expectEqualStrings("y", inner.body.data.identifier.name);
    try std.testing.expect(lam.body.data == .call);
}

test "a `|` on a paren-parameter default is bitwise OR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "h :: (x: i64 = a | b) -> i64 { x }");
    const root = try parser.parse();
    const fd = root.data.root.decls[0].data.fn_decl;
    try expectBitOr(fd.params[0].default_expr.?, "a", "b");
}

test "a closure body inside a paren-parameter default keeps `|` as bitwise OR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "h :: (g: C = |y: i64| y | z) -> i64 { g(0) }");
    const root = try parser.parse();
    const fd = root.data.root.decls[0].data.fn_decl;
    const inner = fd.params[0].default_expr.?.data.lambda;
    try expectBitOr(inner.body, "y", "z");
}

test "a parenthesized closure literal is a block tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { g := if c { (|x: i64| x) } else { (|x: i64| 0 - x) }; }");
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const branch = stmt.data.var_decl.value.?.data.if_expr.then_branch;
    try std.testing.expect(branch.data.block.stmts[0].data == .lambda);
}

test "a closure literal takes no `=>` and no @abi tail" {
    try expectParseErrorAt("f :: () { g := |x: i32| => x; }", "unexpected token in expression", 24);
    try expectParseErrorAt("f :: () { g := |x: i32| @abi(.c) x; }", "unexpected token in expression", 24);
}

test "a closure literal cannot open a statement" {
    try expectParseErrorAt(
        "f :: () { |x: i32| x + 1; }",
        "a closure literal cannot open a statement — bind it (`f := |x| …`) or pass it as an argument",
        10,
    );
}

test "`_{ … }` between the parameter list and the body is the env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64|_{ n = n } x + n");
    try std.testing.expectEqual(@as(usize, 1), lam.env.len);
    try std.testing.expectEqualStrings("n", lam.env[0].name);
    try std.testing.expectEqualStrings("n", lam.env[0].value.data.identifier.name);
    try std.testing.expect(lam.return_type == null);
    try std.testing.expect(lam.body.data == .binary_op);
}

test "the env precedes the return type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64|_{ k = n * 2, j = 1 } -> i64 x * k");
    try std.testing.expectEqual(@as(usize, 2), lam.env.len);
    try std.testing.expectEqualStrings("k", lam.env[0].name);
    try std.testing.expect(lam.env[0].value.data == .binary_op);
    try std.testing.expectEqualStrings("j", lam.env[1].name);
    try std.testing.expectEqualStrings("i64", lam.return_type.?.data.type_expr.name);
}

test "an empty `_{ }` is a written env, and no `_{` at all is not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const empty = try pipeLambda(arena.allocator(), "|x: i64|_{ } x + 1");
    try std.testing.expect(empty.has_env);
    try std.testing.expectEqual(@as(usize, 0), empty.env.len);
    const absent = try pipeLambda(arena.allocator(), "|x: i64| x + 1");
    try std.testing.expect(!absent.has_env);
}

test "`_ {` with a space is an identifier and a brace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64| _ { n = n }");
    try std.testing.expectEqual(@as(usize, 0), lam.env.len);
    try std.testing.expect(lam.body.data == .juxtaposition);
    try std.testing.expectEqualStrings("_", lam.body.data.juxtaposition.expr.data.identifier.name);
}

test "a bare env field is a copy of the enclosing name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64|_{ n } x + n");
    try std.testing.expectEqual(@as(usize, 1), lam.env.len);
    try std.testing.expectEqualStrings("n", lam.env[0].name);
    try std.testing.expectEqualStrings("n", lam.env[0].value.data.identifier.name);
}

test "bare and written env fields mix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lam = try pipeLambda(arena.allocator(), "|x: i64|_{ bias, k = n * 2 } x + bias + k");
    try std.testing.expectEqual(@as(usize, 2), lam.env.len);
    try std.testing.expectEqualStrings("bias", lam.env[0].name);
    try std.testing.expect(lam.env[0].value.data == .identifier);
    try std.testing.expectEqualStrings("k", lam.env[1].name);
    try std.testing.expect(lam.env[1].value.data == .binary_op);
}

test "an env field is a name or a named expression" {
    try expectParseErrorAt(
        "f :: () { g := |x: i64|_{ 1 } x; }",
        "an env field is `n` or `n = expr`",
        26,
    );
    try expectParseErrorAt(
        "f :: () { g := |x: i64|_{ x + 1 } x; }",
        "an env field is `n` or `n = expr`",
        26,
    );
}

test "`_{` outside a closure header is refused" {
    try expectParseErrorAt(
        "f :: () { v := _{ n = 1 }; }",
        "`_{ … }` is a closure literal's env and follows its `|params|`; `.{ … }` is a struct literal",
        15,
    );
}

test "a trailing block's header takes an env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { each(xs) { |x|_{ n = n } g(x + n); }; }");
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const jx = stmt.data.juxtaposition;
    try std.testing.expect(jx.has_header);
    try std.testing.expectEqual(@as(usize, 1), jx.env.len);
    try std.testing.expectEqualStrings("n", jx.env[0].name);
}

/// The bounds on the first parameter's binder in `f :: (a: <binder>) { }`.
fn binderBounds(arena: std.mem.Allocator, binder: []const u8) ![]const *Node {
    const src = try std.fmt.allocPrintSentinel(arena, "f :: (a: {s}) {{ }}", .{binder}, 0);
    var parser = try Parser.init(arena, src);
    const root = try parser.parse();
    return root.data.root.decls[0].data.fn_decl.params[0].type_expr.data.type_expr.protocol_constraints;
}

test "a function-type bound head is `/` plus a function type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bounds = try binderBounds(arena.allocator(), "$F/(i64) -> i64");
    try std.testing.expectEqual(@as(usize, 1), bounds.len);
    const fty = bounds[0].data.function_type_expr;
    try std.testing.expectEqual(@as(usize, 1), fty.param_types.len);
    try std.testing.expectEqualStrings("i64", fty.param_types[0].data.type_expr.name);
    try std.testing.expectEqualStrings("i64", fty.return_type.?.data.type_expr.name);
}

test "a `/` after a function-type head's return opens the next bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bounds = try binderBounds(arena.allocator(), "$F/(i64) -> i64/Ord");
    try std.testing.expectEqual(@as(usize, 2), bounds.len);
    try std.testing.expect(bounds[0].data == .function_type_expr);
    try std.testing.expectEqualStrings("Ord", bounds[1].data.type_expr.name);
}

test "a function-type bound head carries its return" {
    try expectParseErrorAt(
        "f :: (a: $F/(i64)) { }",
        "the '->' belongs to a function-type head — write '(i64) -> void' for a callable that returns nothing",
        12,
    );
}

test "$ introduces type parameters inside a function-type bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: (g: $F/($A) -> $R, a: A) -> R { return g(a); }");
    const root = try parser.parse();
    const tps = root.data.root.decls[0].data.fn_decl.type_params;
    try std.testing.expectEqual(@as(usize, 3), tps.len);
    try std.testing.expectEqualStrings("F", tps[0].name);
    try std.testing.expectEqualStrings("A", tps[1].name);
    try std.testing.expectEqualStrings("R", tps[2].name);
    try std.testing.expect(!tps[0].is_variadic);
    try std.testing.expect(!tps[1].is_variadic);
    try std.testing.expect(!tps[2].is_variadic);
}

test "..$Name inside a function-type bound is a pack type parameter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: (g: $F/(..$A) -> $R) { }");
    const root = try parser.parse();
    const tps = root.data.root.decls[0].data.fn_decl.type_params;
    try std.testing.expectEqual(@as(usize, 3), tps.len);
    try std.testing.expectEqualStrings("F", tps[0].name);
    try std.testing.expectEqualStrings("A", tps[1].name);
    try std.testing.expectEqualStrings("R", tps[2].name);
    try std.testing.expect(!tps[0].is_variadic);
    try std.testing.expect(tps[1].is_variadic);
    try std.testing.expect(!tps[2].is_variadic);
}

test "an impl head is a function type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(
        arena.allocator(),
        "impl (i64) -> i64 for Accumulator { call :: (self: *Accumulator, x: i64) -> i64 { x } }",
    );
    const root = try parser.parse();
    const ib = root.data.root.decls[0].data.impl_block;
    try std.testing.expectEqualStrings("", ib.protocol_name);
    try std.testing.expectEqual(@as(usize, 0), ib.protocol_type_args.len);
    const fty = ib.protocol_fn_type.?.data.function_type_expr;
    try std.testing.expectEqualStrings("i64", fty.param_types[0].data.type_expr.name);
    try std.testing.expectEqualStrings("i64", fty.return_type.?.data.type_expr.name);
    try std.testing.expectEqualStrings("Accumulator", ib.target_type);
    try std.testing.expectEqualStrings("call", ib.methods[0].data.fn_decl.name);
}

test "parse match with else arm" {
    const source =
        \\main :: () {
        \\  x := 5;
        \\  match x {
        \\    case 1: 10;
        \\    else: 99;
        \\  };
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    // second stmt is the match expr (after var decl)
    const match_node = body.data.block.stmts[1];
    try std.testing.expect(match_node.data == .match_expr);
    const arms = match_node.data.match_expr.arms;
    try std.testing.expectEqual(@as(usize, 2), arms.len);
    // first arm has a pattern
    try std.testing.expect(arms[0].pattern != null);
    // second arm is the else arm (null pattern)
    try std.testing.expect(arms[1].pattern == null);
}

test "integer literal overflow error" {
    const source = "main :: () { 99999999999999999999; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const result = parser.parse();
    try std.testing.expectError(error.ParseError, result);
    try std.testing.expectEqualStrings("integer literal overflow", parser.err_msg.?);
}

test "parse a bounded pack parameter (..$xs/P)" {
    const source = "map :: (..$sources/ValueListenable) => sources;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const params = root.data.root.decls[0].data.fn_decl.params;
    try std.testing.expectEqual(@as(usize, 1), params.len);
    const p = params[0];
    try std.testing.expect(p.is_variadic);
    try std.testing.expect(p.is_pack);
    try std.testing.expect(!p.is_comptime);
    try std.testing.expectEqualStrings("sources", p.name);
    try std.testing.expect(p.type_expr.data == .type_expr);
    try std.testing.expectEqualStrings("ValueListenable", p.type_expr.data.type_expr.name);
}

test "a named variadic's annotation is a slice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "count :: (..xs: ?i64) -> i64 { 0 }");
    try std.testing.expectError(error.ParseError, parser.parse());
    try std.testing.expectEqualStrings("a variadic's type must be a slice", parser.err_msg.?);
}

test "a pack takes no function-type bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "count :: (..$fs/(i64) -> i64) -> i64 { 0 }");
    try std.testing.expectError(error.ParseError, parser.parse());
    try std.testing.expectEqualStrings("a pack takes no function-type bound", parser.err_msg.?);
}

test "a pack's type is []Type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var accepted = try Parser.init(arena.allocator(), "count :: (..$ts: []Type) -> i64 { 0 }");
    const p = (try accepted.parse()).data.root.decls[0].data.fn_decl.params[0];
    try std.testing.expect(p.is_variadic and !p.is_pack and !p.is_comptime);
    try std.testing.expect(p.type_expr.data == .slice_type_expr);
    var refused = try Parser.init(arena.allocator(), "count :: (..$xs: Cell(i64)) -> i64 { 0 }");
    try std.testing.expectError(error.ParseError, refused.parse());
    try std.testing.expectEqualStrings("a pack's type must be '[]Type'", refused.err_msg.?);
}

test "parse slice variadic is NOT a pack (..xs: []T)" {
    const source = "join :: (..parts: []string) => parts;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const p = root.data.root.decls[0].data.fn_decl.params[0];
    try std.testing.expect(p.is_variadic);
    try std.testing.expect(!p.is_pack); // slice variadic, not a pack
    try std.testing.expect(p.type_expr.data == .slice_type_expr);
}

test "parse comptime type-pack is NOT a protocol pack (..$args)" {
    const source = "foo :: (..$args) => args;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const p = root.data.root.decls[0].data.fn_decl.params[0];
    try std.testing.expect(p.is_variadic);
    try std.testing.expect(p.is_comptime); // comptime type pack
    try std.testing.expect(!p.is_pack); // not the protocol-constrained form
}

// ── Pack expansion in the four positions ──────────────────────────────
// All spread forms reuse `spread_expr` (its operand carries any projection /
// type-application); closure-sig packs use ClosureTypeExpr.pack_name +
// pack_projection. Arrow bodies wrap the expression in a block.

test "parse pack expansion: brace value .{..xs}" {
    const source = "f :: () => .{..xs};";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    const lit = body.data.block.stmts[0];
    try std.testing.expect(lit.data == .struct_literal);
    try std.testing.expectEqual(@as(usize, 1), lit.data.struct_literal.field_inits.len);
    const el = lit.data.struct_literal.field_inits[0].value;
    try std.testing.expect(el.data == .spread_expr);
    try std.testing.expect(el.data.spread_expr.operand.data == .identifier);
    try std.testing.expectEqualStrings("xs", el.data.spread_expr.operand.data.identifier.name);
}

test "parse pack expansion: brace value projection .{..xs.value}" {
    const source = "f :: () => .{..xs.value};";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const lit = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const el = lit.data.struct_literal.field_inits[0].value;
    try std.testing.expect(el.data == .spread_expr);
    const op = el.data.spread_expr.operand;
    try std.testing.expect(op.data == .field_access);
    try std.testing.expectEqualStrings("value", op.data.field_access.field);
    try std.testing.expect(op.data.field_access.object.data == .identifier);
    try std.testing.expectEqualStrings("xs", op.data.field_access.object.data.identifier.name);
}

test "parse pack expansion: struct spread field struct { ..F(Ts) }" {
    const source = "g :: (x: struct { ..F(Ts) }) => x;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const ty = root.data.root.decls[0].data.fn_decl.params[0].type_expr;
    try std.testing.expect(ty.data == .struct_decl);
    try std.testing.expectEqual(@as(usize, 1), ty.data.struct_decl.field_types.len);
    const field = ty.data.struct_decl.field_types[0].?;
    try std.testing.expect(field.data == .spread_expr);
    const op = field.data.spread_expr.operand;
    try std.testing.expect(op.data == .parameterized_type_expr);
    try std.testing.expectEqualStrings("F", op.data.parameterized_type_expr.name);
}

test "parse pack expansion: closure sig projection Closure(..sources.T)" {
    const source = "h :: (cb: Closure(..sources.T) -> i32) => cb;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const ty = root.data.root.decls[0].data.fn_decl.params[0].type_expr;
    try std.testing.expect(ty.data == .closure_type_expr);
    try std.testing.expectEqualStrings("sources", ty.data.closure_type_expr.pack_name.?);
    try std.testing.expectEqualStrings("T", ty.data.closure_type_expr.pack_projection.?);
}

test "parse closure sig bare pack Closure(..Ts) has no projection" {
    const source = "j :: (cb: Closure(..Ts) -> i32) => cb;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const ty = root.data.root.decls[0].data.fn_decl.params[0].type_expr;
    try std.testing.expect(ty.data == .closure_type_expr);
    try std.testing.expectEqualStrings("Ts", ty.data.closure_type_expr.pack_name.?);
    try std.testing.expect(ty.data.closure_type_expr.pack_projection == null);
}

test "parse pack expansion: call-arg spread q(..xs) reuses spread_expr" {
    const source = "k :: () => q(..xs);";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const call = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(call.data == .call);
    try std.testing.expectEqual(@as(usize, 1), call.data.call.args.len);
    try std.testing.expect(call.data.call.args[0].data == .spread_expr);
}

// ── `error { ... }` decls + `!` / `!Named` type exprs ──

test "parse error-set decl: members carry payload types" {
    const source = "FooError :: error { A; B: i32; C: struct { v: i32; at: i64 } }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 1), root.data.root.decls.len);
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .error_set_decl);
    try std.testing.expectEqualStrings("FooError", decl.data.error_set_decl.name);
    const tags = decl.data.error_set_decl.tag_names;
    try std.testing.expectEqual(@as(usize, 3), tags.len);
    try std.testing.expectEqualStrings("A", tags[0]);
    const payloads = decl.data.error_set_decl.tag_types;
    try std.testing.expectEqual(@as(usize, 3), payloads.len);
    try std.testing.expect(payloads[0] == null);
    try std.testing.expectEqualStrings("i32", payloads[1].?.data.type_expr.name);
    try std.testing.expect(payloads[2].?.data == .struct_decl);
    try std.testing.expectEqual(@as(usize, 2), payloads[2].?.data.struct_decl.field_names.len);
}

test "parse error-set decl: a trailing `;` closes the last member" {
    const source = "E :: error { Only; };";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .error_set_decl);
    const tags = decl.data.error_set_decl.tag_names;
    try std.testing.expectEqual(@as(usize, 1), tags.len);
    try std.testing.expectEqualStrings("Only", tags[0]);
    try std.testing.expectEqual(@as(usize, 0), decl.data.error_set_decl.tag_types.len);
}

test "parse error-set decl: `error {}` holds no member" {
    const source = "E :: error {}";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .error_set_decl);
    try std.testing.expectEqual(@as(usize, 0), decl.data.error_set_decl.tag_names.len);
}

test "parse error-set composition: an inline set is a `|` operand" {
    const source = "Extended :: FooError | error { Extra: string }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .const_decl);
    const composed = decl.data.const_decl.value;
    try std.testing.expect(composed.data == .binary_op);
    try std.testing.expectEqual(ast.BinaryOp.Op.bit_or, composed.data.binary_op.op);
    try std.testing.expectEqualStrings("FooError", composed.data.binary_op.lhs.data.identifier.name);
    const inline_set = composed.data.binary_op.rhs;
    try std.testing.expect(inline_set.data == .error_set_decl);
    try std.testing.expectEqualStrings("Extra", inline_set.data.error_set_decl.tag_names[0]);
}

test "parse error-set composition: an inline set heads the declaration" {
    const source = "Extended :: error { Extra } | FooError;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .const_decl);
    try std.testing.expectEqualStrings("Extended", decl.data.const_decl.name);
    const composed = decl.data.const_decl.value;
    try std.testing.expect(composed.data.binary_op.lhs.data == .error_set_decl);
    try std.testing.expectEqualStrings("FooError", composed.data.binary_op.rhs.data.identifier.name);
}

test "parse bare failable return: inferred `!`" {
    const source = "f :: () -> ! { 0; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
    try std.testing.expect(rt.data == .error_type_expr);
    try std.testing.expect(rt.data.error_type_expr.operands.len == 0);
}

test "parse bare failable return: named `!Foo`" {
    const source = "f :: () -> !ParseErr { 0; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
    try std.testing.expect(rt.data == .error_type_expr);
    try std.testing.expectEqualStrings("ParseErr", rt.data.error_type_expr.operands[0]);
}

test "parse single-value failable `-> (T, !)`" {
    const source = "f :: () -> (i32, !) { 0; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
    try std.testing.expect(rt.data == .tuple_type_expr);
    const fields = rt.data.tuple_type_expr.field_types;
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expect(fields[0].data == .type_expr);
    try std.testing.expectEqualStrings("i32", fields[0].data.type_expr.name);
    try std.testing.expect(fields[1].data == .error_type_expr);
    try std.testing.expect(fields[1].data.error_type_expr.operands.len == 0);
}

test "parse multi-value named failable `-> (A, B, !Foo)`" {
    const source = "f :: () -> (i32, i64, !ParseErr) { 0; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
    try std.testing.expect(rt.data == .return_type_expr or rt.data == .tuple_type_expr);
    const fields = if (rt.data == .return_type_expr) rt.data.return_type_expr.field_types else rt.data.tuple_type_expr.field_types;
    try std.testing.expectEqual(@as(usize, 3), fields.len);
    try std.testing.expect(fields[2].data == .error_type_expr);
    try std.testing.expectEqualStrings("ParseErr", fields[2].data.error_type_expr.operands[0]);
}

test "parse channel: a qualified member and a parenthesized composition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var one = try Parser.init(arena.allocator(), "f :: () -> !IoErr.Canceled { 0; }");
    const member = (try one.parse()).data.root.decls[0].data.fn_decl.return_type.?;
    try std.testing.expectEqual(@as(usize, 1), member.data.error_type_expr.operands.len);
    try std.testing.expectEqualStrings("IoErr.Canceled", member.data.error_type_expr.operands[0]);

    var many = try Parser.init(arena.allocator(), "f :: () -> !(IoErr.Failed | Other.Failure) { 0; }");
    const composed = (try many.parse()).data.root.decls[0].data.fn_decl.return_type.?;
    const operands = composed.data.error_type_expr.operands;
    try std.testing.expectEqual(@as(usize, 2), operands.len);
    try std.testing.expectEqualStrings("IoErr.Failed", operands[0]);
    try std.testing.expectEqualStrings("Other.Failure", operands[1]);
}

test "parse channel: a one-operand parenthesized composition is rejected" {
    const source = "f :: () -> !(IoErr) { 0; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "parse bare failable `-> T !` is rejected" {
    const source = "f :: () -> i32 ! { 0; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "parse bare-paren failable `-> (!, i32)` is rejected" {
    const source = "f :: () -> (!, i32) { 0; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "parse bare-paren failable `-> (i32, !, i64)` is rejected" {
    const source = "f :: () -> (i32, !, i64) { 0; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "round-trip print: terminated array, slice and many-pointer types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][:0]const u8{ "[4:0]u8", "[:1]u8", "[:0]i64", "[*:0]i8", "[3]u8", "[]u8", "[*]i8" }) |spelling| {
        const source = try std.fmt.allocPrintSentinel(arena.allocator(), "f :: (x: {s}) {{ 0; }}", .{spelling}, 0);
        var parser = try Parser.init(arena.allocator(), source);
        const root = try parser.parse();
        const te = root.data.root.decls[0].data.fn_decl.params[0].type_expr;
        var aw = std.Io.Writer.Allocating.init(arena.allocator());
        try print.printNode(te, &aw.writer);
        try std.testing.expectEqualStrings(spelling, aw.writer.toArrayList().items);
    }
}

test "round-trip print: function, closure, binder and inline aggregate types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][:0]const u8{
        "(n: i32, [*]u8, ...) -> i32 @abi(.c)",
        "Closure(*Event, ..$args) -> (i64, !)",
        "Closure(..A) -> R",
        "$T/Eq",
        "$args[1]",
        "(x: i64, !E)",
        "struct { a: i64; b: []u8 = 0; }",
        "enum u8 { a = 1; b; c = else; }",
    }) |spelling| {
        const source = try std.fmt.allocPrintSentinel(arena.allocator(), "f :: (x: {s}) {{ 0; }}", .{spelling}, 0);
        var parser = try Parser.init(arena.allocator(), source);
        const root = try parser.parse();
        const te = root.data.root.decls[0].data.fn_decl.params[0].type_expr;
        var aw = std.Io.Writer.Allocating.init(arena.allocator());
        try print.printNode(te, &aw.writer);
        try std.testing.expectEqualStrings(spelling, aw.writer.toArrayList().items);
    }
    var parser = try Parser.init(arena.allocator(), "f :: ($T: Type/Eq, x: T) { 0; }");
    const root = try parser.parse();
    var aw = std.Io.Writer.Allocating.init(arena.allocator());
    try print.printNode(root.data.root.decls[0].data.fn_decl.params[0].type_expr, &aw.writer);
    try std.testing.expectEqualStrings("Type/Eq", aw.writer.toArrayList().items);
}

test "round-trip print: a `\\\\` literal joins its lines with a newline" {
    const source: [:0]const u8 = "v :: \\\\one\n     \\\\two\n;";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const v = root.data.root.decls[0].data.const_decl.value;
    try std.testing.expectEqualStrings("one\ntwo", v.data.string_literal.raw);
    var aw = std.Io.Writer.Allocating.init(arena.allocator());
    try print.printNode(v, &aw.writer);
    try std.testing.expectEqualStrings("\\\\one\n\\\\two\n", aw.writer.toArrayList().items);
}

test "round-trip print: error-set decl" {
    const source = "ParseErr :: error { BadDigit; Overflow: i32; Empty }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    var aw = std.Io.Writer.Allocating.init(arena.allocator());
    try print.printNode(root.data.root.decls[0], &aw.writer);
    try std.testing.expectEqualStrings(source, aw.writer.toArrayList().items);
}

test "print: failable result list with pointer + named error renders canonically" {
    // A single value + named error channel `(*Handle, !IoErr)` renders back as
    // the canonical parenthesized result list.
    const source = "open :: () -> (*Handle, !IoErr) { 0; }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
    var aw = std.Io.Writer.Allocating.init(arena.allocator());
    try print.printNode(rt, &aw.writer);
    try std.testing.expectEqualStrings("(*Handle, !IoErr)", aw.writer.toArrayList().items);
}

test "round-trip print: bare inferred and named error types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    {
        var parser = try Parser.init(arena.allocator(), "f :: () -> ! { 0; }");
        const root = try parser.parse();
        const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
        var aw = std.Io.Writer.Allocating.init(arena.allocator());
        try print.printNode(rt, &aw.writer);
        try std.testing.expectEqualStrings("!", aw.writer.toArrayList().items);
    }
    {
        var parser = try Parser.init(arena.allocator(), "f :: () -> !ParseErr { 0; }");
        const root = try parser.parse();
        const rt = root.data.root.decls[0].data.fn_decl.return_type.?;
        var aw = std.Io.Writer.Allocating.init(arena.allocator());
        try print.printNode(rt, &aw.writer);
        try std.testing.expectEqualStrings("!ParseErr", aw.writer.toArrayList().items);
    }
}

// ── raise / try / catch + precedence + pipe ──

/// Parse `src` (a single `f :: () { ... }` decl) and return its body's first
/// statement node.
fn e02FirstStmt(alloc: std.mem.Allocator, src: [:0]const u8) anyerror!*Node {
    var parser = try Parser.init(alloc, src);
    const root = try parser.parse();
    return root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
}

/// Parse `src` (a `f :: () { v := EXPR; }` decl) and return the EXPR node.
fn e02FirstValue(alloc: std.mem.Allocator, src: [:0]const u8) anyerror!*Node {
    const stmt = try e02FirstStmt(alloc, src);
    return stmt.data.var_decl.value.?;
}

/// An operator expression's tree in prefix form: `(add a (?? b c))`.
fn e02Shape(alloc: std.mem.Allocator, node: *const Node) anyerror![]const u8 {
    return switch (node.data) {
        .identifier => |id| id.name,
        .type_expr => |t| t.name,
        .int_literal => |l| try std.fmt.allocPrint(alloc, "{d}", .{l.value}),
        .bool_literal => |l| if (l.value) "true" else "false",
        .null_literal => "null",
        .call => |c| try std.fmt.allocPrint(alloc, "{s}()", .{try e02Shape(alloc, c.callee)}),
        .binary_op => |b| try std.fmt.allocPrint(alloc, "({s} {s} {s})", .{ @tagName(b.op), try e02Shape(alloc, b.lhs), try e02Shape(alloc, b.rhs) }),
        .chained_comparison => |c| blk: {
            var out = std.Io.Writer.Allocating.init(alloc);
            try out.writer.print("({s} {s}", .{ @tagName(c.ops[0]), try e02Shape(alloc, c.operands[0]) });
            for (c.operands[1..], 0..) |operand, i| {
                if (i > 0) try out.writer.print(" {s}", .{@tagName(c.ops[i])});
                try out.writer.print(" {s}", .{try e02Shape(alloc, operand)});
            }
            try out.writer.writeByte(')');
            break :blk out.writer.toArrayList().items;
        },
        .null_coalesce => |n| try std.fmt.allocPrint(alloc, "(?? {s} {s})", .{ try e02Shape(alloc, n.lhs), try e02Shape(alloc, n.rhs) }),
        .catch_expr => |c| try std.fmt.allocPrint(alloc, "(catch {s} {s})", .{ try e02Shape(alloc, c.operand), try e02Shape(alloc, c.body) }),
        .cast_expr => |c| try std.fmt.allocPrint(alloc, "({s} {s} {s})", .{ if (c.is_checked) "as?" else "as", try e02Shape(alloc, c.operand), try e02Shape(alloc, c.type_expr) }),
        .try_expr => |t| try std.fmt.allocPrint(alloc, "(try {s})", .{try e02Shape(alloc, t.operand)}),
        .return_expr => |r| try std.fmt.allocPrint(alloc, "(return {s})", .{try e02Shape(alloc, r.value.?)}),
        .if_expr => |ie| try std.fmt.allocPrint(alloc, "(if {s})", .{try e02Shape(alloc, ie.condition)}),
        else => @tagName(node.data),
    };
}

/// Each `.{ expression, shape }` parses as `v := expression;` to the tree
/// `e02Shape` spells as `shape`.
fn expectShapes(cases: []const [2][]const u8) !void {
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const src = try std.fmt.allocPrintSentinel(a, "f :: () {{ v := {s}; }}", .{case[0]}, 0);
        std.testing.expectEqualStrings(case[1], try e02Shape(a, try e02FirstValue(a, src))) catch |err| {
            std.debug.print("expression: {s}\n", .{case[0]});
            return err;
        };
    }
}

fn e02ExpectPrints(alloc: std.mem.Allocator, node: *const Node, expected: []const u8) !void {
    var aw = std.Io.Writer.Allocating.init(alloc);
    try print.printNode(node, &aw.writer);
    try std.testing.expectEqualStrings(expected, aw.writer.toArrayList().items);
}

test "cast parses: a as i8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := a as i8; }");
    try std.testing.expect(v.data == .cast_expr and !v.data.cast_expr.is_checked);
    try e02ExpectPrints(arena.allocator(), v, "a as i8");
}

test "a glued ? makes the checked query, a spaced ? an optional target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const q = try e02FirstValue(arena.allocator(), "f :: () { v := x as? i64; }");
    try std.testing.expect(q.data == .cast_expr and q.data.cast_expr.is_checked);
    try std.testing.expect(q.data.cast_expr.type_expr.data != .optional_type_expr);
    const o = try e02FirstValue(arena.allocator(), "f :: () { v := x as ?i64; }");
    try std.testing.expect(o.data == .cast_expr and !o.data.cast_expr.is_checked);
    try std.testing.expect(o.data.cast_expr.type_expr.data == .optional_type_expr);
}

test "cast is looser than unary minus and tighter than *" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const n = try e02FirstValue(arena.allocator(), "f :: () { v := -x as i8; }");
    try std.testing.expect(n.data == .cast_expr);
    try std.testing.expect(n.data.cast_expr.operand.data == .unary_op);
    const m = try e02FirstValue(arena.allocator(), "f :: () { v := a * b as f64; }");
    try std.testing.expect(m.data == .binary_op and m.data.binary_op.rhs.data == .cast_expr);
    try e02ExpectPrints(arena.allocator(), n, "-x as i8");
}

test "a cast under a prefix or a postfix prints parenthesized" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const n = try e02FirstValue(arena.allocator(), "f :: () { v := -(x as f64); }");
    try e02ExpectPrints(arena.allocator(), n, "-(x as f64)");
    const m = try e02FirstValue(arena.allocator(), "f :: () { v := (x as Foo).bar; }");
    try e02ExpectPrints(arena.allocator(), m, "(x as Foo).bar");
}

test "a / after a cast to a binder divides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := x as $T / 2; }");
    try std.testing.expect(v.data == .binary_op and v.data.binary_op.op == .div);
    try std.testing.expect(v.data.binary_op.lhs.data == .cast_expr);
}

test "the cast spellings x.(T) and x?.(T) are parse errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.ParseError, e02FirstValue(arena.allocator(), "f :: () { v := x.(i64); }"));
    try std.testing.expectError(error.ParseError, e02FirstValue(arena.allocator(), "f :: () { v := x?.(i64); }"));
}

test "a member named as takes ?! after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := s.as?!; }");
    try std.testing.expect(v.data == .force_unwrap);
    try std.testing.expect(v.data.force_unwrap.operand.data == .field_access);
}

test "try binds tighter than ??: try foo() ?? try boo()" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := try foo() ?? try boo(); }");
    try std.testing.expect(v.data == .null_coalesce);
    try std.testing.expect(v.data.null_coalesce.lhs.data == .try_expr);
    try std.testing.expect(v.data.null_coalesce.rhs.data == .try_expr);
}

test "?? is right-associative: a ?? b ?? c => a ?? (b ?? c)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := try a() ?? try b() ?? try c(); }");
    try std.testing.expect(v.data == .null_coalesce);
    // LHS is the first operand; RHS is the nested (b ?? c).
    try std.testing.expect(v.data.null_coalesce.lhs.data == .try_expr);
    try std.testing.expect(v.data.null_coalesce.rhs.data == .null_coalesce);
    try std.testing.expect(v.data.null_coalesce.rhs.data.null_coalesce.lhs.data == .try_expr);
}

test "try prefix stacks under xx: xx try foo()" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := xx try foo(); }");
    try std.testing.expect(v.data == .unary_op and v.data.unary_op.op == .xx);
    try std.testing.expect(v.data.unary_op.operand.data == .try_expr);
}

test "catch sits above try: `try { block } catch` handles the try" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := try { g() } catch { 0 }; }");
    try std.testing.expect(v.data == .catch_expr);
    const tried = v.data.catch_expr.operand;
    try std.testing.expect(tried.data == .try_expr);
    try std.testing.expect(tried.data.try_expr.operand.data == .block);
}

test "catch no binding, braced body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := foo() catch { }; }");
    try std.testing.expect(v.data == .catch_expr);
    try std.testing.expect(v.data.catch_expr.binding == null);
    try std.testing.expect(v.data.catch_expr.body.data == .block);
}

test "catch with binding, block body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := foo() catch |e| { bar(); }; }");
    try std.testing.expect(v.data == .catch_expr);
    try std.testing.expectEqualStrings("e", v.data.catch_expr.binding.?);
    try std.testing.expect(v.data.catch_expr.body.data == .block);
}

test "catch with binding, bare-expression body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := foo() catch |e| bar(); }");
    try std.testing.expect(v.data == .catch_expr);
    try std.testing.expectEqualStrings("e", v.data.catch_expr.binding.?);
    try std.testing.expect(v.data.catch_expr.body.data == .call);
}

test "catch body is a match over the binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := foo() catch |e| match e { case .Empty: 0; else: 1; }; }");
    try std.testing.expect(v.data == .catch_expr);
    try std.testing.expect(v.data.catch_expr.body.data == .match_expr);
    try std.testing.expectEqual(@as(usize, 2), v.data.catch_expr.body.data.match_expr.arms.len);
    // subject is the binding identifier
    try std.testing.expect(v.data.catch_expr.body.data.match_expr.subject.data == .identifier);
    try std.testing.expectEqualStrings("e", v.data.catch_expr.body.data.match_expr.subject.data.identifier.name);
}

test "a `catch` body takes the next `catch`: a() catch b() catch 0 => a() catch (b() catch 0)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := a() catch b() catch 0; }");
    try std.testing.expect(v.data == .catch_expr);
    try std.testing.expect(v.data.catch_expr.operand.data == .call);
    const body = v.data.catch_expr.body;
    try std.testing.expect(body.data == .catch_expr);
    try std.testing.expect(body.data.catch_expr.operand.data == .call);
    try std.testing.expect(body.data.catch_expr.body.data == .int_literal);
}

test "a `catch` without a binding takes a body without braces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try e02FirstValue(arena.allocator(), "f :: () { v := foo() catch fallback; }");
    try std.testing.expect(v.data.catch_expr.binding == null);
    try std.testing.expectEqualStrings("fallback", v.data.catch_expr.body.data.identifier.name);
}

test "catch binds tighter than ?? and the infix tiers below it, and looser than as" {
    try expectShapes(&.{
        .{ "a + foo() catch 1 + 2", "(add (add a (catch foo() 1)) 2)" },
        .{ "a() catch x as i64", "(catch a() (as x i64))" },
        .{ "a() catch null ?? 0", "(?? (catch a() null) 0)" },
        .{ "a() catch try b() ?? 0", "(?? (catch a() (try b())) 0)" },
        .{ "opt ?? a() catch 0", "(?? opt (catch a() 0))" },
        .{ "a() catch 0 == 1", "(eq (catch a() 0) 1)" },
        .{ "a() catch false and ok", "(and_op (catch a() false) ok)" },
    });
}

test "?? binds tighter than * / % and looser than catch and as" {
    try expectShapes(&.{
        .{ "a ?? b + c", "(add (?? a b) c)" },
        .{ "a + b ?? c", "(add a (?? b c))" },
        .{ "a ?? b == c", "(eq (?? a b) c)" },
        .{ "a ?? b and c", "(and_op (?? a b) c)" },
        .{ "a or b ?? c", "(or_op a (?? b c))" },
        .{ "av as? i64 ?? 0", "(?? (as? av i64) 0)" },
        .{ "a ?? b as i64", "(?? a (as b i64))" },
        .{ "a ?? return b + c", "(?? a (return (add b c)))" },
        .{ "a ?? b * c", "(mul (?? a b) c)" },
        .{ "a * b ?? c", "(mul a (?? b c))" },
    });
}

test "a bitwise operator binds tighter than a comparison" {
    try expectShapes(&.{
        .{ "a & b == c", "(eq (bit_and a b) c)" },
        .{ "a | b == c", "(eq (bit_or a b) c)" },
        .{ "if a & b == 0 then 1 else 2", "(if (eq (bit_and a b) 0))" },
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try e02FirstStmt(arena.allocator(), "f :: () { if a & b == 0 { } }");
    try std.testing.expect(!s.data.if_expr.is_inline);
    try std.testing.expectEqualStrings("(eq (bit_and a b) 0)", try e02Shape(arena.allocator(), s.data.if_expr.condition));
}

test "is and in chain with no comparison" {
    for ([_][:0]const u8{
        "f :: () { v := a is i64 is bool; }",
        "f :: () { v := a == b is bool; }",
        "f :: () { v := a < b < c is bool; }",
        "f :: () { v := a in b in c; }",
    }) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try Parser.init(arena.allocator(), src);
        try std.testing.expectError(error.ParseError, parser.parse());
    }
    try expectParseErrorAt(
        "f :: () { v := a is i64 == true; }",
        "`==` does not chain with `is` — put one comparison in parentheses: `(a is b) == c`",
        24,
    );
    try expectShapes(&.{
        .{ "(a is i64) is bool", "(is_op (is_op a i64) bool)" },
        .{ "(a is i64) == true", "(eq (is_op a i64) true)" },
        .{ "a is i64 and b is f64", "(and_op (is_op a i64) (is_op b f64))" },
        .{ "a < b <= c", "(lt a b lte c)" },
    });
}

test "an operator that binds tighter than `is` takes no `is` test on its left" {
    for ([_][:0]const u8{
        "f :: () { v := a is i64 & true; }",
        "f :: () { v := a is i64 + 1; }",
        "f :: () { v := a is i64 & true == false; }",
    }) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try Parser.init(arena.allocator(), src);
        try std.testing.expectError(error.ParseError, parser.parse());
    }
    try expectParseErrorAt(
        "f :: () { v := a is i64 as bool; }",
        "`as` binds tighter than `is` — put the `is` test in parentheses: `(a is T) as b`",
        24,
    );
    try expectShapes(&.{
        .{ "(a is i64) as bool", "(as (is_op a i64) bool)" },
        .{ "a is i64 and b", "(and_op (is_op a i64) b)" },
    });
}

test "a type argument takes a shift" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: (v: @Vector(1 << 2, f32)) {}");
    const root = try parser.parse();
    const vector = root.data.root.decls[0].data.fn_decl.params[0].type_expr.data.parameterized_type_expr;
    try std.testing.expectEqualStrings("(shl 1 2)", try e02Shape(arena.allocator(), vector.args[0]));
}

test "a `|` after `catch` opens the binding, never a closure literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bound = try e02FirstValue(arena.allocator(), "f :: () { v := foo() catch |x| x; }");
    try std.testing.expectEqualStrings("x", bound.data.catch_expr.binding.?);
    try std.testing.expect(bound.data.catch_expr.body.data == .identifier);

    const grouped = try e02FirstValue(arena.allocator(), "f :: () { v := foo() catch (|x: i64| x); }");
    try std.testing.expect(grouped.data.catch_expr.binding == null);
    try std.testing.expect(grouped.data.catch_expr.body.data == .lambda);

    try expectParseErrorAt(
        "f :: () { v := foo() catch |x: i64| x; }",
        "after `catch`, `|e|` binds the error — a closure literal used as the fallback is parenthesized: `catch (|x| …)`",
        27,
    );
}

test "raise variable form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try e02FirstStmt(arena.allocator(), "f :: () { raise e; }");
    try std.testing.expect(s.data == .raise_expr);
    try std.testing.expect(s.data.raise_expr.tag.data == .identifier);
}

test "a payload brace group juxtaposes the member it constructs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try e02FirstStmt(arena.allocator(), "f :: () { raise .C{ v = 1, at = 0 }; }");
    const constructed = s.data.raise_expr.tag;
    try std.testing.expect(constructed.data == .juxtaposition);
    const member = constructed.data.juxtaposition.expr;
    try std.testing.expect(member.data == .enum_literal);
    try std.testing.expectEqualStrings("C", member.data.enum_literal.name);
    try std.testing.expectEqual(@as(usize, 2), constructed.data.juxtaposition.block.data.block.stmts.len);
}

test "`defer if` is a defer over an if, not a production of its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try e02FirstStmt(arena.allocator(), "f :: () { defer if !keep close(h); }");
    try std.testing.expect(s.data == .defer_stmt);
    const cond_cleanup = s.data.defer_stmt.expr;
    try std.testing.expect(cond_cleanup.data == .if_expr);
    try std.testing.expect(cond_cleanup.data.if_expr.is_inline);
    try std.testing.expect(cond_cleanup.data.if_expr.then_branch.data == .call);
    try std.testing.expect(cond_cleanup.data.if_expr.else_branch == null);
}

test "`then` delimits a result whose first token would continue the condition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const with_then = try e02FirstValue(arena.allocator(), "f :: () { v := if a < b then *a else null; }");
    const branch = with_then.data.if_expr.then_branch;
    try std.testing.expect(branch.data == .unary_op and branch.data.unary_op.op == .address_of);
    try std.testing.expect(with_then.data.if_expr.else_branch.?.data == .null_literal);

    // Without `then` the same tokens read as one condition, leaving no result.
    var glued = try Parser.init(arena.allocator(), "f :: () { v := if a < b *a else null; }");
    try std.testing.expectError(error.ParseError, glued.parse());
}

test "a jump's operand runs to the end of the expression the jump stands in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const coalesce = try e02FirstValue(arena.allocator(), "f :: () { v := a ?? return b ?? c; }");
    try std.testing.expectEqualStrings("a", coalesce.data.null_coalesce.lhs.data.identifier.name);
    const returned = coalesce.data.null_coalesce.rhs.data.return_expr.value.?;
    try std.testing.expectEqualStrings("b", returned.data.null_coalesce.lhs.data.identifier.name);
}

test "a `,` after a `return` that opens no statement belongs to what the `return` stands in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const call = try e02FirstValue(arena.allocator(), "f :: () { v := g(a ?? return b, c); }");
    try std.testing.expectEqual(@as(usize, 2), call.data.call.args.len);
    try std.testing.expectEqualStrings("c", call.data.call.args[1].data.identifier.name);
}

test "a `return` before the `{` of a header's body has no operand" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { while a ?? return { g(); } }");
    const root = try parser.parse();
    const loop = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0].data.while_expr;
    try std.testing.expect(loop.condition.data.null_coalesce.rhs.data.return_expr.value == null);
}

test "a `return` before the `then` of an inline `if` has no operand" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const inline_if = try e02FirstValue(arena.allocator(), "f :: () { v := if a catch |e| return then 1 else 2; }");
    try std.testing.expect(inline_if.data.if_expr.condition.data.catch_expr.body.data.return_expr.value == null);
}

test "raise rejected inside a defer body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { defer { raise .X; } }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "return rejected inside a defer body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { defer { return; } }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "break rejected inside a defer body (transitive through a loop)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { defer { for i in 0..1 { break; } } }");
    try std.testing.expectError(error.ParseError, parser.parse());
}

test "return inside a closure within a cleanup body is allowed" {
    // A closure is its own function boundary: parseClosure clears the cleanup
    // flags, so `return` from the closure body is legal even inside `defer`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { defer g(|x: i32| -> i32 { return x; }); }");
    _ = try parser.parse();
}

test "control-flow legal after the cleanup body (flag restored)" {
    // The cleanup-body flag must not leak to statements that follow the defer.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: () { defer cleanup(); return; }");
    _ = try parser.parse();
}

test "`|>` is not an operator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.ParseError, e02FirstValue(arena.allocator(), "f :: () { v := x |> g(a); }"));
    try std.testing.expectError(error.ParseError, e02FirstValue(arena.allocator(), "f :: () { v := x |> g; }"));
}

test "round-trip print: try / or precedence / raise / catch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try e02ExpectPrints(a, try e02FirstValue(a, "f :: () { v := try foo(); }"), "try foo()");
    try e02ExpectPrints(a, try e02FirstValue(a, "f :: () { v := try foo() or try boo(); }"), "try foo() or try boo()");
    try e02ExpectPrints(a, try e02FirstStmt(a, "f :: () { raise error.BadDigit; }"), "raise error.BadDigit");
    try e02ExpectPrints(a, try e02FirstStmt(a, "f :: () { raise e; }"), "raise e");
    try e02ExpectPrints(a, try e02FirstValue(a, "f :: () { v := foo() catch |e| bar(); }"), "foo() catch |e| bar()");
    try e02ExpectPrints(a, try e02FirstValue(a, "f :: () { v := foo() catch |e| { bar(); }; }"), "foo() catch |e| { bar(); }");
    try e02ExpectPrints(a, try e02FirstValue(a, "f :: () { v := foo() catch { bar(); }; }"), "foo() catch { bar(); }");
}

test "round-trip print: parentheses where the operator tiers regroup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "a ?? (b + c)", "a ?? (b + c)" },
        .{ "foo() catch (1 + 2)", "foo() catch (1 + 2)" },
        .{ "(a ?? b) + c", "a ?? b + c" },
        .{ "(a & b) == c", "a & b == c" },
        .{ "try f() catch 0", "try f() catch 0" },
        .{ "(a catch b) catch c", "(a catch b) catch c" },
        .{ "(f() catch 0) as i32", "(f() catch 0) as i32" },
        .{ "(f() catch return 1) + 2", "(f() catch return 1) + 2" },
        .{ "(a ?? return 1) + 2", "(a ?? return 1) + 2" },
        .{ "if c then (a ?? if d { g(); }) else 2", "if c then (a ?? if d { g(); }) else 2" },
        .{ "(a is i64) == true", "(a is i64) == true" },
        .{ "(a is i64) as bool", "(a is i64) as bool" },
        .{ "(a ?? b) ?? c", "(a ?? b) ?? c" },
        .{ "a & (b == c)", "a & (b == c)" },
        .{ "(a in s) == true", "(a in s) == true" },
    }) |case| {
        const src = try std.fmt.allocPrintSentinel(a, "f :: () {{ v := {s}; }}", .{case[0]}, 0);
        try e02ExpectPrints(a, try e02FirstValue(a, src), case[1]);
    }
}

test "round-trip print: a match over the catch binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try e02FirstValue(a, "f :: () { v := foo() catch |e| match e { case .Empty: 0; else: 1; }; }");
    try e02ExpectPrints(a, v, "foo() catch |e| match e { case .Empty: 0; else: 1; }");
}

test "try in statement position (propagate, discard value)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try e02FirstStmt(arena.allocator(), "f :: () { try must_init(); }");
    try std.testing.expect(s.data == .try_expr);
    try std.testing.expect(s.data.try_expr.operand.data == .call);
}

test "full failable function parses end-to-end (every failable form)" {
    const source =
        \\parse :: (s: string) -> (i32, !ParseErr) {
        \\    v := try inner(s) ?? 0;
        \\    w := other(s) catch |e2| { return 0; };
        \\    if bad(s) { raise error.BadDigit; }
        \\    return v;
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .fn_decl);
    try std.testing.expectEqualStrings("parse", decl.data.fn_decl.name);
    // return type is a multi-value result list ending in `!ParseErr`
    const rt = decl.data.fn_decl.return_type.?;
    try std.testing.expect(rt.data == .tuple_type_expr);
    const fields = rt.data.tuple_type_expr.field_types;
    try std.testing.expect(fields[fields.len - 1].data == .error_type_expr);
    try std.testing.expectEqualStrings("ParseErr", fields[fields.len - 1].data.error_type_expr.operands[0]);
    // body statement kinds
    const stmts = decl.data.fn_decl.body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 4), stmts.len);
    try std.testing.expect(stmts[0].data == .var_decl and stmts[0].data.var_decl.value.?.data == .null_coalesce);
    try std.testing.expect(stmts[1].data == .var_decl and stmts[1].data.var_decl.value.?.data == .catch_expr);
    try std.testing.expect(stmts[2].data == .if_expr);
    try std.testing.expect(stmts[3].data == .return_expr);
}

test "parse Type{ fields } as a juxtaposition" {
    const source =
        \\Point :: struct { x: i64; y: i64; }
        \\main :: () {
        \\  p := Point{ x = 1, y = 2 };
        \\  q := Point{};
        \\  r: Point = .{};
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[1].data.fn_decl.body;
    const stmts = body.data.block.stmts;
    try std.testing.expect(stmts[0].data == .var_decl);
    const p_init = stmts[0].data.var_decl.value.?;
    try std.testing.expect(p_init.data == .juxtaposition);
    try std.testing.expectEqualStrings("Point", p_init.data.juxtaposition.expr.data.identifier.name);
    try std.testing.expectEqual(@as(usize, 2), p_init.data.juxtaposition.block.data.block.stmts.len);
    const q_init = stmts[1].data.var_decl.value.?;
    try std.testing.expect(q_init.data == .juxtaposition);
    try std.testing.expectEqual(@as(usize, 0), q_init.data.juxtaposition.block.data.block.stmts.len);
    // Contextual .{} is a primary, not a juxtaposition.
    const r_init = stmts[2].data.var_decl.value.?;
    try std.testing.expect(r_init.data == .struct_literal);
    try std.testing.expect(r_init.data.struct_literal.struct_name == null);
    try std.testing.expect(r_init.data.struct_literal.type_expr == null);
}

test "a backticked keyword labels a literal field" {
    const source =
        \\main :: () {
        \\  a := .{ `if = 2 };
        \\  b := Pair{ `push = 7 };
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmts = root.data.root.decls[0].data.fn_decl.body.data.block.stmts;
    const a_init = stmts[0].data.var_decl.value.?;
    try std.testing.expect(a_init.data == .struct_literal);
    try std.testing.expectEqualStrings("if", a_init.data.struct_literal.field_inits[0].name.?);
    const b_init = stmts[1].data.var_decl.value.?;
    try std.testing.expect(b_init.data == .juxtaposition);
    const item = b_init.data.juxtaposition.block.data.block.stmts[0];
    try std.testing.expect(item.data == .assignment);
    try std.testing.expectEqualStrings("push", item.data.assignment.target.data.identifier.name);
}

test "a bare keyword does not label a literal field" {
    try expectParseErrorAt("main :: () { a := .{ if = 2 }; }", "unexpected token in expression", 24);
    try expectParseErrorAt("main :: () { b := Pair{ push = 7 }; }", "unexpected token in expression", 29);
}

test "parse an empty brace after an argument call as a juxtaposition" {
    // Neither spelling decides: tight, spaced, a wide gap, a type-expr
    // argument, a value argument, a lowercase or PascalCase callee, and `*x`.
    const source =
        \\main :: () {
        \\  a := List(i64){};
        \\  b := List(i64) {};
        \\  c := List(Move)     {};
        \\  d := Box(pair){};
        \\  e := Buf(16){};
        \\  f := list(i64){};
        \\  g := Group(n) {};
        \\  h := render(*screen) {};
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    for (body.data.block.stmts) |stmt| {
        const init_expr = stmt.data.var_decl.value.?;
        try std.testing.expect(init_expr.data == .juxtaposition);
        const jx = init_expr.data.juxtaposition;
        try std.testing.expect(jx.expr.data == .call);
        try std.testing.expectEqual(@as(usize, 1), jx.expr.data.call.args.len);
        try std.testing.expectEqual(@as(usize, 0), jx.block.data.block.stmts.len);
    }
}

test "parse a comment-only body as a juxtaposition too" {
    const source =
        \\main :: () {
        \\  b := Box(pair){ // nothing yet
        \\  };
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    const init_expr = body.data.block.stmts[0].data.var_decl.value.?;
    try std.testing.expect(init_expr.data == .juxtaposition);
}

test "parse a juxtaposition continues only on a dot" {
    // `.len` chains onto the juxtaposition; the next statement starts on its own.
    const source =
        \\main :: () {
        \\  n := List(i64){}.len;
        \\  Group(n) {};
        \\  m := 1;
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmts = root.data.root.decls[0].data.fn_decl.body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 3), stmts.len);
    const chained = stmts[0].data.var_decl.value.?;
    try std.testing.expect(chained.data == .field_access);
    try std.testing.expect(chained.data.field_access.object.data == .juxtaposition);
    try std.testing.expect(stmts[1].data == .juxtaposition);
}

test "parse a juxtaposition does not stack" {
    // `T { fields } { stmts }` is the aggregate, then an ordinary scope — with
    // the `;` that ends the first statement.
    const source =
        \\main :: () {
        \\  p := T { x = 1 };
        \\  {
        \\    work();
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmts = root.data.root.decls[0].data.fn_decl.body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 2), stmts.len);
    try std.testing.expect(stmts[0].data.var_decl.value.?.data == .juxtaposition);
    try std.testing.expect(stmts[1].data == .block);
}

test "a second brace group on one line wants the terminator" {
    try expectParseErrorAt(
        "main :: () { p := T { x = 1 } { work(); } }",
        "expected ';'",
        30,
    );
}

test "parse a statement ending in a juxtaposition takes its terminator" {
    const source =
        \\main :: () {
        \\  identity.begin_build();
        \\  {
        \\    work();
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmts = root.data.root.decls[0].data.fn_decl.body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 2), stmts.len);
    try std.testing.expect(stmts[0].data == .call);
    try std.testing.expect(stmts[1].data == .block);
}

test "parse a wrapped brace juxtaposes the same way" {
    const source =
        \\main :: () {
        \\  screen := vstack(12.0)
        \\  {
        \\    Label { text = "x" };
        \\  };
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmts = root.data.root.decls[0].data.fn_decl.body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 1), stmts.len);
    const jx = stmts[0].data.var_decl.value.?.data.juxtaposition;
    try std.testing.expect(jx.expr.data == .call);
    try std.testing.expectEqual(@as(usize, 1), jx.block.data.block.stmts.len);
    try std.testing.expect(jx.block.data.block.stmts[0].data == .juxtaposition);
}

test "infix continues past a juxtaposition's brace" {
    const source =
        \\main :: () {
        \\  n := f() { } + x;
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmts = root.data.root.decls[0].data.fn_decl.body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 1), stmts.len);
    const sum = stmts[0].data.var_decl.value.?;
    try std.testing.expect(sum.data == .binary_op and sum.data.binary_op.op == .add);
    try std.testing.expect(sum.data.binary_op.lhs.data == .juxtaposition);
}

test "an if value does not juxtapose" {
    const source =
        \\main :: () {
        \\  x := if true { 1 } else { 2 }
        \\  { print("{}", x); }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmts = root.data.root.decls[0].data.fn_decl.body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 2), stmts.len);
    try std.testing.expect(stmts[0].data.var_decl.value.?.data == .if_expr);
    try std.testing.expect(stmts[1].data == .block);
}

test "parse a zero-arg empty brace as a juxtaposition" {
    const source =
        \\f :: (body: Closure()) { body(); }
        \\main :: () { f(){} }
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[1].data.fn_decl.body;
    const jx = body.data.block.stmts[0];
    try std.testing.expect(jx.data == .juxtaposition);
    try std.testing.expect(jx.data.juxtaposition.expr.data == .call);
    try std.testing.expect(!jx.data.juxtaposition.has_header);
}

test "a juxtaposed block's header is its closure's parameter list" {
    const source =
        \\main :: () {
        \\  each(xs) { |x: i64, k| print("{}\n", x + k); }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const jx = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0].data.juxtaposition;
    try std.testing.expect(jx.has_header);
    try std.testing.expectEqual(@as(usize, 2), jx.params.len);
    try std.testing.expectEqualStrings("x", jx.params[0].name);
    try std.testing.expectEqualStrings("i64", jx.params[0].type_expr.data.type_expr.name);
    try std.testing.expectEqualStrings("k", jx.params[1].name);
    try std.testing.expect(jx.params[1].type_expr.data == .inferred_type);
    try std.testing.expect(jx.block.data == .block);
}

test "a juxtaposed header is a function boundary inside a defer body" {
    const source =
        \\main :: () {
        \\  defer { each(xs) { |x| return; } }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const defer_stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const jx = defer_stmt.data.defer_stmt.expr.data.block.stmts[0].data.juxtaposition;
    try std.testing.expect(jx.has_header);
    try std.testing.expectEqual(@as(usize, 1), jx.params.len);
}

test "an empty pipe pair is a juxtaposed header" {
    const source =
        \\main :: () {
        \\  each(xs) { || }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const jx = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0].data.juxtaposition;
    try std.testing.expect(jx.has_header);
    try std.testing.expectEqual(@as(usize, 0), jx.params.len);
}

test "parse compound and multi-argument type applications as juxtapositions" {
    // `[]u8` → slice_type_expr; `?i64` → optional_type_expr;
    // `(i64) -> i64` → function_type_expr; `Vec(3, f32)` mixes value + type
    // args. Every shape reaches the callee the same way.
    const source =
        \\main :: () {
        \\  xs := List([]u8){};
        \\  ps := List(*Node){};
        \\  os := List(?i64){};
        \\  fs := Marker((i64) -> i64, [:0]u8){};
        \\  vs := Vec(3, f32){};
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    for (body.data.block.stmts) |stmt| {
        const init_expr = stmt.data.var_decl.value.?;
        try std.testing.expect(init_expr.data == .juxtaposition);
        try std.testing.expect(init_expr.data.juxtaposition.expr.data == .call);
    }
}

test "parse rejects separator-dot Type.{}" {
    const source =
        \\main :: () {
        \\  p := Point.{ x = 1 };
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const result = parser.parse();
    try std.testing.expectError(error.ParseError, result);
    try std.testing.expect(parser.err_msg != null);
    try std.testing.expect(std.mem.indexOf(u8, parser.err_msg.?, "named aggregate") != null);
}

test "parse a self-trailing block on a juxtaposition binds self" {
    const source =
        \\main :: () {
        \\  b := Button{ label = "x" }.{
        \\    self.label = "y";
        \\  };
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    const init_expr = body.data.block.stmts[0].data.var_decl.value.?;
    try std.testing.expect(init_expr.data == .juxtaposition);
    try std.testing.expect(init_expr.data.juxtaposition.init_block != null);
    try std.testing.expectEqualStrings("self", init_expr.data.juxtaposition.init_block_self.?);
}

test "a self-trailing header names the binding" {
    const source =
        \\main :: () {
        \\  b := Button{ label = "x" }.{ |btn|
        \\    btn.label = "y";
        \\  };
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    const init_expr = body.data.block.stmts[0].data.var_decl.value.?;
    try std.testing.expectEqualStrings("btn", init_expr.data.juxtaposition.init_block_self.?);
    try std.testing.expectEqual(@as(usize, 1), init_expr.data.juxtaposition.init_block.?.data.block.stmts.len);
}

test "a self-trailing block on a contextual literal stays a struct literal" {
    const source =
        \\main :: () {
        \\  use(.{ f }.{ |s| s.f = 2; });
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const call = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    const arg = call.data.call.args[0];
    try std.testing.expect(arg.data == .struct_literal);
    try std.testing.expectEqualStrings("s", arg.data.struct_literal.init_block_self.?);
}

test "a self-trailing header binds one name" {
    try expectParseErrorAt(
        "main :: () { b := Button{ label = \"x\" }.{ |a, b| a.label = \"y\"; }; }",
        "a self-trailing block's header binds one name: `.{ |s| … }`",
        43,
    );
}

test "a second self-trailing block is refused" {
    try expectParseErrorAt(
        "main :: () { b := Button{ label = \"x\" }.{ self.a = 1; }.{ self.b = 2; }; }",
        "a struct literal already has a following block",
        56,
    );
}

test "parse push Context { fields } { body } without parens" {
    const source =
        \\main :: () {
        \\  push Context{ allocator = context.allocator } {
        \\    x := 1;
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    const stmt = body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .push_stmt);
    const ctx = stmt.data.push_stmt.context_expr;
    try std.testing.expect(ctx.data == .juxtaposition);
    try std.testing.expect(ctx.data.juxtaposition.init_block == null);
    try std.testing.expect(stmt.data.push_stmt.body.data == .block);
}

test "parse push over a value keeps the brace as the body" {
    const source =
        \\main :: () {
        \\  push ctx { x := 1; }
        \\  push self.dctx { y := 2; }
        \\  push .{ allocator = a } { z := 3; }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmts = root.data.root.decls[0].data.fn_decl.body.data.block.stmts;
    try std.testing.expectEqual(@as(usize, 3), stmts.len);
    try std.testing.expect(stmts[0].data.push_stmt.context_expr.data == .identifier);
    try std.testing.expect(stmts[1].data.push_stmt.context_expr.data == .field_access);
    try std.testing.expect(stmts[2].data.push_stmt.context_expr.data == .struct_literal);
    for (stmts) |s| try std.testing.expectEqual(@as(usize, 1), s.data.push_stmt.body.data.block.stmts.len);
}

test "parse a juxtaposition inside a push context field value" {
    const source =
        \\main :: () {
        \\  push Ctx { n = Box(i64){ 1 } } { }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .push_stmt);
    const ctx = stmt.data.push_stmt.context_expr;
    try std.testing.expect(ctx.data == .juxtaposition);
    const item = ctx.data.juxtaposition.block.data.block.stmts[0];
    try std.testing.expect(item.data == .assignment);
    try std.testing.expect(item.data.assignment.value.data == .juxtaposition);
    try std.testing.expect(item.data.assignment.value.data.juxtaposition.expr.data == .call);
}

test "parse a juxtaposition inside a grouped push context" {
    const source =
        \\main :: () {
        \\  push (vstack(8) { x(); }) { }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .push_stmt);
    const ctx = stmt.data.push_stmt.context_expr;
    try std.testing.expect(ctx.data == .juxtaposition);
    try std.testing.expect(ctx.data.juxtaposition.expr.data == .call);
}

test "parse a juxtaposition inside a push context call argument" {
    const source =
        \\main :: () {
        \\  push wrap(vstack(8) { x(); }) { y(); }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .push_stmt);
    const ctx = stmt.data.push_stmt.context_expr;
    try std.testing.expect(ctx.data == .call);
    try std.testing.expectEqual(@as(usize, 1), ctx.data.call.args.len);
    try std.testing.expect(ctx.data.call.args[0].data == .juxtaposition);
    try std.testing.expectEqual(@as(usize, 1), stmt.data.push_stmt.body.data.block.stmts.len);
}

test "parse a juxtaposition inside a push .{ } field value" {
    const source =
        \\main :: () {
        \\  push .{ b = Box(i64){ 1 } } { }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .push_stmt);
    const ctx = stmt.data.push_stmt.context_expr;
    try std.testing.expect(ctx.data == .struct_literal);
    const value = ctx.data.struct_literal.field_inits[0].value;
    try std.testing.expect(value.data == .juxtaposition);
    try std.testing.expect(value.data.juxtaposition.expr.data == .call);
    try std.testing.expect(stmt.data.push_stmt.body.data == .block);
}

test "parse a juxtaposition inside a for-header .[ ] element" {
    const source =
        \\main :: () {
        \\  for x in .[ Label { text = "a" } ] { g(); }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .for_expr);
    const iterable = stmt.data.for_expr.iterables[0].expr;
    try std.testing.expect(iterable.data == .array_literal);
    try std.testing.expect(iterable.data.array_literal.elements[0].data == .juxtaposition);
    try std.testing.expectEqual(@as(usize, 1), stmt.data.for_expr.body.data.block.stmts.len);
}

test "parse a juxtaposition inside an if-header index" {
    const source =
        \\main :: () {
        \\  if xs[Pt{ 1 }.x] { g(); }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .if_expr);
    const cond = stmt.data.if_expr.condition;
    try std.testing.expect(cond.data == .index_expr);
    try std.testing.expect(cond.data.index_expr.index.data.field_access.object.data == .juxtaposition);
    try std.testing.expectEqual(@as(usize, 1), stmt.data.if_expr.then_branch.data.block.stmts.len);
}

test "parse a juxtaposition inside a Type.[ ] under a match subject" {
    const source =
        \\main :: () {
        \\  match Pt.[ Pt{ 1 } ][0] { case .a: 1; }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .match_expr);
    const subject = stmt.data.match_expr.subject;
    try std.testing.expect(subject.data == .index_expr);
    const arr = subject.data.index_expr.object;
    try std.testing.expect(arr.data == .array_literal);
    try std.testing.expect(arr.data.array_literal.elements[0].data == .juxtaposition);
    try std.testing.expectEqual(@as(usize, 1), stmt.data.match_expr.arms.len);
}

test "parse a juxtaposition inside a brace-as-primary if condition" {
    const source =
        \\main :: () {
        \\  if { Pt { 1 }.x } == 1 { g(); }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .if_expr);
    const cond = stmt.data.if_expr.condition;
    try std.testing.expect(cond.data == .binary_op and cond.data.binary_op.op == .eq);
    const inner = cond.data.binary_op.lhs.data.block.stmts[0];
    try std.testing.expect(inner.data.field_access.object.data == .juxtaposition);
}

test "parse a catch-bare tail in a while header keeps the body brace" {
    const source =
        \\main :: () {
        \\  while mk(n) catch |e| false { n = n + 1; }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .while_expr);
    try std.testing.expect(stmt.data.while_expr.condition.data == .catch_expr);
    try std.testing.expectEqual(@as(usize, 1), stmt.data.while_expr.body.data.block.stmts.len);
}

test "parse a named aggregate ending an if header only when parenthesized" {
    const source =
        \\main :: () {
        \\  if (Button{ label = "x" }.ready) { g(); }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .if_expr);
    const cond = stmt.data.if_expr.condition;
    try std.testing.expect(cond.data == .field_access);
    try std.testing.expect(cond.data.field_access.object.data == .juxtaposition);
    try std.testing.expectEqual(@as(usize, 1), stmt.data.if_expr.then_branch.data.block.stmts.len);
    // Unparenthesized, the header keeps the brace: the aggregate's `{` is the body.
    try expectParseErrorAt(
        "main :: () {\n  if Button{ label = \"x\" }.ready { g(); }\n}",
        "expected ';'",
        38,
    );
}

test "parse if cond { body } is not Type{}" {
    const source =
        \\main :: () {
        \\  if neg { x = 1; }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    const root = try parser.parse();
    const body = root.data.root.decls[0].data.fn_decl.body;
    const ife = body.data.block.stmts[0];
    try std.testing.expect(ife.data == .if_expr);
    try std.testing.expect(ife.data.if_expr.condition.data == .identifier);
    try std.testing.expectEqualStrings("neg", ife.data.if_expr.condition.data.identifier.name);
}

test "parse `if x == y {` stays an if over a comparison" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "main :: () {\n  if x == y { g(); }\n}");
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .if_expr);
    const cond = stmt.data.if_expr.condition;
    try std.testing.expect(cond.data == .binary_op and cond.data.binary_op.op == .eq);
}

test "parse the match subject as a header expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // A call subject: the `{` opens the arm list, not a trailing block on `f`.
    var parser = try Parser.init(arena.allocator(), "main :: () {\n  match f(1) { case .a: |v| v; }\n}");
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .match_expr);
    const me = stmt.data.match_expr;
    try std.testing.expect(me.subject.data == .call);
    try std.testing.expectEqual(@as(usize, 1), me.arms.len);
    try std.testing.expectEqualStrings("v", me.arms[0].capture.?);
}

test "parse empty braces after a call subject as the arm list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "main :: () {\n  match f(1) {}\n}");
    const root = try parser.parse();
    const stmt = root.data.root.decls[0].data.fn_decl.body.data.block.stmts[0];
    try std.testing.expect(stmt.data == .match_expr);
    try std.testing.expect(stmt.data.match_expr.subject.data == .call);
    try std.testing.expectEqual(@as(usize, 0), stmt.data.match_expr.arms.len);
}

test "parse inline match as a comptime match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "inline match @host.os {\n  case .macos: X :: 1;\n  else: X :: 2;\n}");
    const root = try parser.parse();
    const decl = root.data.root.decls[0];
    try std.testing.expect(decl.data == .match_expr);
    try std.testing.expect(decl.data.match_expr.is_comptime);
    const subject = decl.data.match_expr.subject;
    try std.testing.expect(subject.data == .field_access);
    try std.testing.expectEqualStrings("os", subject.data.field_access.field);
    try std.testing.expectEqualStrings("@host", subject.data.field_access.object.data.identifier.name);
}

/// Parse `src`, expect `error.ParseError`, and pin both the diagnostic text
/// and the byte offset it reports at.
fn expectParseErrorAt(src: [:0]const u8, msg: []const u8, offset: u32) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), src);
    try std.testing.expectError(error.ParseError, parser.parse());
    try std.testing.expectEqualStrings(msg, parser.err_msg orelse "");
    try std.testing.expectEqual(offset, parser.err_offset orelse std.math.maxInt(u32));
}

test "unterminated paren in grouping position fails as tuple" {
    // isFunctionTypeExprAtLParen sees no closer and declines; the grouping
    // parse then runs into EOF.
    try expectParseErrorAt("x := (a, b\n", "product values use `.{ … }` (e.g. `t := .{a, b}`)", 7);
    try expectParseErrorAt("x := ((a, b)\n", "product values use `.{ … }` (e.g. `t := .{a, b}`)", 8);
}

test "crossed delimiters report missing closer at the unexpected token" {
    // The paren scan passes `]` through unmatched; the element parse reports
    // the missing `)` at the bracket.
    try expectParseErrorAt("x := (a]; y := 1;", "expected ')'", 7);
}

test "function-type path without closer fails as tuple" {
    // tagAfterParenGroup finds no `)` before EOF, so the `->` never counts as
    // a function type and the tuple refusal fires.
    try expectParseErrorAt("F :: (i32, i32 -> i32;", "product values use `.{ … }` (e.g. `t := .{a, b}`)", 9);
}

test "return-type inline struct without closer reports missing brace" {
    // hasFnBodyAfterArrow parks at .eof and classifies no body; the alias
    // parse then demands the struct body's `}`.
    try expectParseErrorAt("f :: () -> struct { x: i64;", "expected '}'", 27);
}

test "unterminated aggregate reports missing brace" {
    try expectParseErrorAt("x := Plan{ a = 1", "expected '}'", 16);
}

test "param list missing closer fails as tuple" {
    try expectParseErrorAt("f :: (a: i32 { 1 }", "product values use `.{ … }` (e.g. `t := .{a, b}`)", 6);
}

test "peekTag saturates at the eof row for any runtime offset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "x :: 1;");
    try std.testing.expectEqual(Tag.semicolon, parser.peekTag(3));
    try std.testing.expectEqual(Tag.eof, parser.peekTag(4));
    var offset: usize = 5;
    while (offset < 100) : (offset += 17) {
        try std.testing.expectEqual(Tag.eof, parser.peekTag(offset));
    }
}

test "a lex OOM during construction surfaces as error.OutOfMemory, never ParseError" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, Parser.init(failing.allocator(), "x :: 1;"));
}

test "malformed source fails at parse, not at construction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), "f :: (");
    try std.testing.expectError(error.ParseError, parser.parse());
}
