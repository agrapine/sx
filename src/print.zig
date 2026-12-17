//! AST round-trip printer.
//!
//! Reconstructs sx source text from AST nodes: every node kind the parser
//! builds prints as a spelling that parses back to the same tree. Operands are
//! parenthesized where the parser's precedence would otherwise regroup them.
//! A node no source spelling produces on its own (a `jni_env_block`, a
//! `trailing_block` outside its call, a `match_arm`, an `inferred_type` or
//! `intrinsic_expr` outside the slot that holds it, an open set without its
//! options) is `error.UnsupportedNode`.

const std = @import("std");
const ast = @import("ast.zig");
const contracts = @import("contracts.zig");
const cpu_features = @import("cpu_features.zig");
const token = @import("sxlex").token;

const Node = ast.Node;
const Writer = *std.Io.Writer;

/// How tightly a node holds together against the tokens around it. A child
/// printed where a tighter binding is required is parenthesized.
const Level = struct {
    /// Runs to the right as far as the grammar lets it (`return`, an inline
    /// `if`, a closure, `-> R`, a `catch` or `??` that ends in one of these)
    /// or is a block form.
    const open: u8 = 0;
    const logical_or: u8 = 1;
    const logical_and: u8 = 2;
    const comparison: u8 = 3;
    const bit_or: u8 = 4;
    const bit_xor: u8 = 5;
    const bit_and: u8 = 6;
    const shift: u8 = 7;
    const additive: u8 = 8;
    const multiplicative: u8 = 9;
    const null_coalesce: u8 = 10;
    const catch_op: u8 = 11;
    const cast: u8 = 12;
    const prefix: u8 = 13;
    const postfix: u8 = 14;
};

/// Print a node back to source text, with its `private` marker.
pub fn printNode(node: *const Node, writer: Writer) anyerror!void {
    if (node.visibility == .private) try writer.writeAll("private ");
    try emit(node, Level.open, writer);
}

fn emit(node: *const Node, min: u8, writer: Writer) anyerror!void {
    if (level(node) < min) {
        try writer.writeByte('(');
        try emitBare(node, writer);
        try writer.writeByte(')');
    } else {
        try emitBare(node, writer);
    }
}

fn level(node: *const Node) u8 {
    return switch (node.data) {
        .binary_op => |b| binaryLevel(b.op),
        .chained_comparison => Level.comparison,
        .null_coalesce => |n| if (opensRight(n.rhs)) Level.open else Level.null_coalesce,
        .catch_expr => |c| if (opensRight(c.body)) Level.open else Level.catch_op,
        .cast_expr => Level.cast,
        .unary_op => Level.prefix,
        .try_expr,
        .optional_type_expr,
        .pointer_type_expr,
        .slice_type_expr,
        .many_pointer_type_expr,
        .array_type_expr,
        .error_type_expr,
        .spread_expr,
        => Level.prefix,
        .raise_expr,
        .return_expr,
        .lambda,
        .comptime_expr,
        .insert_expr,
        .function_type_expr,
        .bound_alternatives,
        .closure_type_expr,
        .if_expr,
        .match_expr,
        .while_expr,
        .for_expr,
        .block,
        .push_stmt,
        .jni_env_block,
        .defer_stmt,
        .assignment,
        .multi_assign,
        .destructure_decl,
        .const_decl,
        .var_decl,
        .fn_decl,
        => Level.open,
        else => Level.postfix,
    };
}

/// The spelling ends in an operand that takes every operator after it (a
/// jump's, an inline `if`'s last branch), in an `if` without `else` that takes
/// an `else` after it, or in such an operand at the right of a `catch` or `??`.
fn opensRight(node: *const Node) bool {
    return switch (node.data) {
        .return_expr, .raise_expr => true,
        .if_expr => |ie| ie.is_inline or ie.else_branch == null or opensRight(ie.else_branch.?),
        .catch_expr => |c| opensRight(c.body),
        .null_coalesce => |n| opensRight(n.rhs),
        else => false,
    };
}

/// The right operand of a `catch` or `??`. A braced form ends at its `}`, and
/// an operand that opens right makes the whole node open, so both print bare.
/// Any other operand binds at `min`.
fn emitRight(node: *const Node, min: u8, writer: Writer) anyerror!void {
    switch (node.data) {
        .block, .match_expr, .if_expr, .return_expr, .raise_expr => try emitBare(node, writer),
        else => try emit(node, min, writer),
    }
}

fn binaryLevel(op: ast.BinaryOp.Op) u8 {
    return switch (op) {
        .or_op => Level.logical_or,
        .and_op => Level.logical_and,
        .bit_or => Level.bit_or,
        .bit_xor => Level.bit_xor,
        .bit_and => Level.bit_and,
        .eq, .neq, .lt, .lte, .gt, .gte, .in_op, .is_op => Level.comparison,
        .shl, .shr => Level.shift,
        .add, .sub => Level.additive,
        .mul, .div, .mod => Level.multiplicative,
    };
}

fn binaryOpStr(op: ast.BinaryOp.Op) []const u8 {
    return switch (op) {
        .or_op => "or",
        .and_op => "and",
        .bit_or => "|",
        .bit_xor => "^",
        .bit_and => "&",
        .eq => "==",
        .neq => "!=",
        .lt => "<",
        .lte => "<=",
        .gt => ">",
        .gte => ">=",
        .in_op => "in",
        .is_op => "is",
        .shl => "<<",
        .shr => ">>",
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .mod => "%",
    };
}

fn assignOpStr(op: ast.Assignment.Op) []const u8 {
    return switch (op) {
        .assign => "=",
        .add_assign => "+=",
        .sub_assign => "-=",
        .mul_assign => "*=",
        .div_assign => "/=",
        .mod_assign => "%=",
        .and_assign => "&=",
        .or_assign => "|=",
        .xor_assign => "^=",
        .shl_assign => "<<=",
        .shr_assign => ">>=",
    };
}

fn emitBare(node: *const Node, writer: Writer) anyerror!void {
    switch (node.data) {
        .root => |r| for (r.decls, 0..) |decl, i| {
            if (i > 0) try writer.writeByte('\n');
            try printStatement(decl, writer);
        },
        .identifier => |id| try writeName(id.name, id.is_raw, writer),
        .enum_literal => |el| {
            try writer.writeByte('.');
            try writer.writeAll(el.name);
        },
        .int_literal => |l| try writer.print("{d}", .{@as(u64, @bitCast(l.value))}),
        .float_literal => |l| try printFloat(l.value, writer),
        .bool_literal => |l| try writer.writeAll(if (l.value) "true" else "false"),
        .null_literal => try writer.writeAll("null"),
        .undef_literal => try writer.writeAll("---"),
        .default_value => try writer.writeAll("@default"),
        .caller_site => try writer.writeAll("@caller"),
        .cpu_has => |set| try printCpuFeatureSet("@cpu.has", set, writer),
        .break_expr => try writer.writeAll("break"),
        .continue_expr => try writer.writeAll("continue"),
        .char_literal => |l| {
            try writer.writeByte('\'');
            try writer.writeAll(l.raw);
            try writer.writeByte('\'');
        },
        .string_literal => |l| try printString(l, writer),
        .comptime_pack_ref => |p| {
            try writer.writeByte('$');
            try writer.writeAll(p.pack_name);
        },
        .pack_index_type_expr => |p| try writer.print("${s}[{d}]", .{ p.pack_name, p.index }),
        .binary_op => |b| {
            const own = binaryLevel(b.op);
            // A comparison chains with a comparison on either side, so each
            // operand of one binds above the tier.
            const lhs_min = if (own == Level.comparison) own + 1 else own;
            try emit(b.lhs, lhs_min, writer);
            try writer.writeByte(' ');
            try writer.writeAll(binaryOpStr(b.op));
            try writer.writeByte(' ');
            if (b.op == .is_op) try emit(b.rhs, Level.open, writer) else try emit(b.rhs, own + 1, writer);
        },
        .chained_comparison => |c| for (c.operands, 0..) |operand, i| {
            if (i > 0) {
                try writer.writeByte(' ');
                try writer.writeAll(binaryOpStr(c.ops[i - 1]));
                try writer.writeByte(' ');
            }
            try emit(operand, Level.comparison + 1, writer);
        },
        .null_coalesce => |n| {
            try emit(n.lhs, Level.null_coalesce + 1, writer);
            try writer.writeAll(" ?? ");
            try emitRight(n.rhs, Level.null_coalesce, writer);
        },
        .unary_op => |u| {
            try writer.writeAll(switch (u.op) {
                .negate => "-",
                .not => "!",
                .bit_not => "~",
                .xx => "xx ",
                .address_of => "*",
                .pre_decrement => "--",
            });
            // `-` before `-x` would lex as `--`.
            const glued = switch (u.op) {
                .negate, .pre_decrement => u.operand.data == .unary_op and (u.operand.data.unary_op.op == .negate or u.operand.data.unary_op.op == .pre_decrement),
                else => false,
            };
            try emit(u.operand, if (glued) Level.postfix + 1 else Level.prefix, writer);
        },
        .try_expr => |t| {
            try writer.writeAll("try ");
            try emit(t.operand, Level.prefix, writer);
        },
        .catch_expr => |c| {
            try emit(c.operand, Level.catch_op + 1, writer);
            try writer.writeAll(" catch");
            if (c.binding) |bnd| {
                try writer.writeAll(" |");
                try writeName(bnd, c.binding_is_raw, writer);
                try writer.writeByte('|');
            }
            try writer.writeByte(' ');
            // A `|` after `catch` opens the binding, so a closure fallback is
            // parenthesized.
            try emitRight(c.body, if (c.body.data == .lambda) Level.postfix else Level.catch_op, writer);
        },
        .raise_expr => |r| {
            try writer.writeAll("raise ");
            try emit(r.tag, Level.open, writer);
        },
        .return_expr => |r| {
            try writer.writeAll("return");
            if (r.value) |v| {
                try writer.writeByte(' ');
                switch (v.data) {
                    .tuple_literal => |tl| if (tl.type_expr == null) {
                        try printTupleElements(tl.elements, writer);
                    } else try emit(v, Level.open, writer),
                    else => try emit(v, Level.open, writer),
                }
            }
        },
        .call => |c| {
            try emitObject(c.callee, false, writer);
            const trailing: ?ast.TrailingBlock = if (c.args.len > 0 and c.args[c.args.len - 1].data == .trailing_block)
                c.args[c.args.len - 1].data.trailing_block
            else
                null;
            const args = if (trailing != null) c.args[0 .. c.args.len - 1] else c.args;
            try writer.writeByte('(');
            for (args, 0..) |arg, i| {
                if (i > 0) try writer.writeAll(", ");
                try emit(arg, Level.open, writer);
            }
            try writer.writeByte(')');
            if (trailing) |tb| {
                const lam = tb.lambda.data.lambda;
                try writer.writeAll(" {");
                if (tb.has_header) {
                    try writer.writeAll(" |");
                    try printParams(lam.params, writer);
                    try writer.writeByte('|');
                    if (lam.has_env) try printEnv(lam.env, writer);
                }
                try printBlockStatements(lam.body, writer);
                try writer.writeAll(" }");
            }
        },
        .named_arg => |na| {
            try writeLabel(na.name, writer);
            try writer.writeAll(" = ");
            try emit(na.value, Level.open, writer);
        },
        .spread_expr => |sp| {
            try writer.writeAll("..");
            try emit(sp.operand, Level.prefix, writer);
        },
        .ffi_intrinsic_call => |f| {
            try writer.writeAll(switch (f.kind) {
                .objc_call => contracts.objc_call_head,
                .jni_call => contracts.jni_call_head,
                .jni_static_call => contracts.jni_static_call_head,
            });
            try writer.writeByte('(');
            try emit(f.return_type, Level.open, writer);
            for (f.args) |arg| {
                try writer.writeAll(", ");
                try emit(arg, Level.open, writer);
            }
            try writer.writeByte(')');
        },
        .index_expr => |ix| {
            try emitObject(ix.object, false, writer);
            try writer.writeByte('[');
            try emit(ix.index, Level.open, writer);
            try writer.writeByte(']');
        },
        .slice_expr => |s| {
            try emitObject(s.object, false, writer);
            try writer.writeByte('[');
            if (s.start) |st| try emit(st, Level.open, writer);
            try writeRange(s.start_exclusive, s.end_inclusive, writer);
            if (s.end) |e| try emit(e, Level.open, writer);
            try writer.writeByte(']');
        },
        .field_access => |fa| {
            try emitObject(fa.object, !fa.is_optional, writer);
            try writer.writeAll(if (fa.is_optional) "?." else ".");
            try writeName(fa.field, fa.field_is_raw, writer);
        },
        .cast_expr => |c| {
            try emit(c.operand, Level.cast, writer);
            try writer.writeAll(if (c.is_checked) " as? " else " as ");
            try emit(c.type_expr, Level.open, writer);
        },
        .deref_expr => |d| {
            try emitObject(d.operand, true, writer);
            try writer.writeAll(".*");
        },
        .force_unwrap => |f| {
            try emitObject(f.operand, false, writer);
            try writer.writeAll("?!");
        },
        .juxtaposition => |jx| {
            if (jx.expr.data == .array_type_expr) {
                try emitBare(jx.expr, writer);
            } else {
                try emitObject(jx.expr, false, writer);
            }
            try writer.writeAll(" {");
            if (jx.has_header) {
                try writer.writeAll(" |");
                try printParams(jx.params, writer);
                try writer.writeByte('|');
                if (jx.has_env) try printEnv(jx.env, writer);
            }
            try printBlockStatements(jx.block, writer);
            try writer.writeAll(" }");
            if (jx.init_block) |ib| try printInitBlock(ib, jx.init_block_self.?, writer);
        },
        .self_block => |sb| {
            try emitObject(sb.operand, true, writer);
            try printInitBlock(sb.block, sb.binder, writer);
        },
        .trailing_block => return error.UnsupportedNode,
        .struct_literal => |sl| {
            if (sl.type_expr) |te| {
                try emitObject(te, false, writer);
                try writer.writeByte(' ');
            } else if (sl.struct_name) |name| {
                try writeName(name, sl.struct_name_is_raw, writer);
                try writer.writeByte(' ');
            } else {
                try writer.writeByte('.');
            }
            try writer.writeByte('{');
            for (sl.field_inits, 0..) |fi, i| {
                try writer.writeAll(if (i > 0) ", " else " ");
                if (fi.name) |name| {
                    try writeLabel(name, writer);
                    if (!fi.was_shorthand) {
                        try writer.writeAll(" = ");
                        try emit(fi.value, Level.open, writer);
                    }
                } else if (fi.value.data == .identifier) {
                    // A bare name alone is the named shorthand.
                    try writer.writeByte('(');
                    try emitBare(fi.value, writer);
                    try writer.writeByte(')');
                } else try emit(fi.value, Level.open, writer);
            }
            try writer.writeAll(if (sl.field_inits.len > 0) " }" else "}");
            if (sl.init_block) |ib| try printInitBlock(ib, sl.init_block_self.?, writer);
        },
        .tuple_literal => |tl| {
            if (tl.type_expr) |te| {
                try emitObject(te, false, writer);
                try writer.writeAll(" {");
            } else try writer.writeAll(".{");
            if (tl.elements.len > 0) {
                try writer.writeByte(' ');
                try printTupleElements(tl.elements, writer);
                try writer.writeByte(' ');
            }
            try writer.writeByte('}');
        },
        .array_literal => |al| {
            if (al.type_expr) |te| try emitObject(te, true, writer);
            try writer.writeAll(".[");
            for (al.elements, 0..) |e, i| {
                if (i > 0) try writer.writeAll(", ");
                try emit(e, Level.open, writer);
            }
            try writer.writeByte(']');
        },
        .lambda => |l| {
            try writer.writeByte('|');
            try printParams(l.params, writer);
            try writer.writeByte('|');
            if (l.has_env) try printEnv(l.env, writer);
            if (l.return_type) |rt| {
                try writer.writeAll(" -> ");
                try emit(rt, Level.open, writer);
            }
            try writer.writeByte(' ');
            // A named error channel continues through a `.`, so a body after
            // one is parenthesized: `-> !Failed (.Nope)`.
            const after_channel = if (l.return_type) |rt| rt.data == .error_type_expr and rt.data.error_type_expr.operands.len > 0 else false;
            if (after_channel and l.body.data != .block) {
                try writer.writeByte('(');
                try emitBare(l.body, writer);
                try writer.writeByte(')');
            } else {
                try emit(l.body, Level.open, writer);
            }
        },
        .comptime_expr => |c| {
            try writer.writeAll("@run ");
            try emit(c.expr, Level.open, writer);
        },
        .insert_expr => |i| {
            try writer.writeAll("@insert ");
            try emit(i.expr, Level.open, writer);
        },
        .error_directive => |e| try writer.print("@error(\"{s}\")", .{e.message}),
        .test_decl => |t| {
            try writer.writeAll("@test(");
            try writeEscapedString(t.name, writer);
            switch (t.stage) {
                .runtime => {},
                .comptime_ => try writer.writeAll(", stage = .comptime"),
                .both => try writer.writeAll(", stage = .both"),
            }
            if (!t.check_leaks) try writer.writeAll(", checkLeaks = false");
            if (t.serial) try writer.writeAll(", serial = true");
            if (t.skip) |reason| {
                try writer.writeAll(", skip = ");
                try writeEscapedString(reason, writer);
            }
            try writer.writeAll(") ");
            try emit(t.body, Level.open, writer);
        },
        .asm_expr => |a| {
            try writer.writeAll("asm ");
            if (a.is_volatile) try writer.writeAll("volatile ");
            try writer.writeAll("{ ");
            try emit(a.template, Level.open, writer);
            for (a.operands) |op| {
                try writer.writeAll(", ");
                if (op.name) |name| try writer.print("[{s}] ", .{name});
                try writer.print("\"{s}\"", .{op.constraint});
                switch (op.role) {
                    .out_value, .out_place => try writer.writeAll(" -> "),
                    .input => try writer.writeAll(" = "),
                }
                try emit(op.payload, if (op.role == .out_place) Level.prefix else Level.open, writer);
            }
            if (a.clobbers.len > 0) {
                try writer.writeAll(", clobbers(");
                for (a.clobbers, 0..) |c, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try writer.writeByte('.');
                    try writer.writeAll(c);
                }
                try writer.writeByte(')');
            }
            try writer.writeAll(" }");
        },
        .asm_global => |a| {
            try writer.writeAll("asm { ");
            try emit(a.template, Level.open, writer);
            try writer.writeAll(" }");
        },
        .block => {
            try writer.writeByte('{');
            try printBlockStatements(node, writer);
            try writer.writeAll(" }");
        },
        .if_expr => |*ie| try printIf(ie, ie.is_comptime, writer),
        .match_expr => |m| {
            if (m.is_comptime) try writer.writeAll("inline ");
            try writer.writeAll("match ");
            try printHeader(m.subject, Level.open, writer);
            try writer.writeAll(" {");
            for (m.arms) |arm| {
                try writer.writeByte(' ');
                if (arm.pattern) |pat| {
                    try writer.writeAll("case ");
                    // A type pattern parses as a type where the arm starts.
                    const at: u8 = switch (pat.data) {
                        .pointer_type_expr, .many_pointer_type_expr, .slice_type_expr, .array_type_expr, .optional_type_expr => Level.open,
                        else => Level.postfix,
                    };
                    try emit(pat, at, writer);
                    try writer.writeByte(':');
                } else {
                    try writer.writeAll("else:");
                }
                if (arm.capture) |name| {
                    try writer.writeAll(" |");
                    try writeName(name, arm.capture_is_raw, writer);
                    try writer.writeByte('|');
                }
                if (arm.is_break) {
                    try writer.writeAll(" break;");
                } else if (arm.body.data.block.produces_value) {
                    try printBlockStatements(arm.body, writer);
                } else {
                    // An arm's statement list yields its last statement; a
                    // braced module arm is a declaration group.
                    try writer.writeAll(" {");
                    try printBlockStatements(arm.body, writer);
                    try writer.writeAll(" }");
                }
            }
            try writer.writeAll(" }");
        },
        .match_arm => return error.UnsupportedNode,
        .while_expr => |w| {
            try writer.writeAll("while ");
            if (w.binding_name) |name| {
                try writeName(name, w.binding_is_raw, writer);
                try writer.writeAll(" := ");
            }
            try printHeader(w.condition, Level.open, writer);
            try writer.writeByte(' ');
            try emitBare(w.body, writer);
        },
        .for_expr => |f| {
            if (f.is_inline) try writer.writeAll("inline ");
            try writer.writeAll("for ");
            for (f.captures, 0..) |cap, i| {
                if (i > 0) try writer.writeAll(", ");
                if (cap.by_ref) try writer.writeByte('*');
                try writeName(cap.name, cap.is_raw, writer);
                if (cap.type_annotation) |ta| {
                    try writer.writeAll(": ");
                    try emit(ta, Level.open, writer);
                }
            }
            if (f.captures.len > 0) try writer.writeAll(" in ");
            for (f.iterables, 0..) |it, i| {
                if (i > 0) try writer.writeAll(", ");
                // An `in` heading the iterable would read as the capture list's.
                try printHeader(it.expr, Level.comparison + 1, writer);
                if (it.is_range) {
                    try writeRange(it.start_exclusive, it.end_inclusive, writer);
                    if (it.range_end) |e| try printHeader(e, Level.open, writer);
                }
            }
            if (f.body.data == .block) {
                try writer.writeByte(' ');
                try emitBare(f.body, writer);
            } else {
                try writer.writeAll(" => ");
                try printStatement(f.body, writer);
            }
        },
        .push_stmt => |p| {
            try writer.writeAll("push ");
            try printHeader(p.context_expr, Level.open, writer);
            try writer.writeByte(' ');
            try emitBare(p.body, writer);
        },
        .jni_env_block => return error.UnsupportedNode,
        .defer_stmt => |d| {
            try writer.writeAll("defer ");
            try emit(d.expr, Level.open, writer);
        },
        .assignment => |a| {
            try emit(a.target, Level.logical_or, writer);
            try writer.writeByte(' ');
            try writer.writeAll(assignOpStr(a.op));
            try writer.writeByte(' ');
            try emit(a.value, Level.open, writer);
        },
        .multi_assign => |m| {
            for (m.targets, 0..) |t, i| {
                if (i > 0) try writer.writeAll(", ");
                try emit(t, Level.logical_or, writer);
            }
            try writer.writeAll(" = ");
            for (m.values, 0..) |v, i| {
                if (i > 0) try writer.writeAll(", ");
                try emit(v, Level.open, writer);
            }
        },
        .destructure_decl => |d| {
            for (d.names, 0..) |name, i| {
                if (i > 0) try writer.writeAll(", ");
                try writeName(name, d.name_is_raw[i], writer);
            }
            try writer.writeAll(" := ");
            try emit(d.value, Level.open, writer);
        },
        .const_decl => |c| {
            try writeName(c.name, c.is_raw, writer);
            if (c.type_annotation) |ta| {
                try writer.writeAll(" : ");
                try emit(ta, Level.open, writer);
                try printStorage(c.storage, writer);
                if (c.is_export) try printLinkage("@export", null, c.export_name, writer);
                try writer.writeAll(" : ");
            } else {
                try writer.writeAll(" :: ");
            }
            try emit(c.value, Level.open, writer);
        },
        .var_decl => |v| {
            try writeName(v.name, v.is_raw, writer);
            if (v.type_annotation) |ta| {
                try writer.writeAll(" : ");
                try emit(ta, Level.open, writer);
                try printStorage(v.storage, writer);
                if (v.is_extern) {
                    try printLinkage("@extern", v.extern_lib, v.extern_name, writer);
                } else {
                    if (v.is_export) try printLinkage("@export", null, v.export_name, writer);
                    if (v.value) |val| {
                        try writer.writeAll(" = ");
                        try emit(val, Level.open, writer);
                    }
                }
            } else {
                try writer.writeAll(" := ");
                try emit(v.value.?, Level.open, writer);
            }
        },
        .fn_decl => |fd| {
            try writeName(fd.name, fd.is_raw, writer);
            try writer.writeAll(" :: ");
            try printFnDecl(&fd, writer);
        },
        .param => |p| try printParam(p, writer),
        .inferred_type, .intrinsic_expr => return error.UnsupportedNode,
        .context_extend_decl => |c| {
            try writer.writeAll("@context.extend ");
            try writer.writeAll(c.name);
            try writer.writeAll(": ");
            try emit(c.type_expr, Level.open, writer);
            if (c.default_expr) |d| {
                try writer.writeAll(" = ");
                try emit(d, Level.open, writer);
            }
        },
        .import_decl => |i| {
            if (i.name) |name| {
                try writeName(name, i.is_raw, writer);
                try writer.writeAll(" :: ");
            }
            try writer.print("@import \"{s}\"", .{i.path});
        },
        .namespace_decl => |n| {
            try writeName(n.name, n.is_raw, writer);
            try writer.print(" :: @import \"{s}\"", .{n.target_module_path});
        },
        .c_import_decl => |c| {
            if (c.name) |name| {
                try writeName(name, c.is_raw, writer);
                try writer.writeAll(" :: ");
            }
            try writer.writeAll("@import c {");
            for (c.includes) |s| try writer.print(" @include \"{s}\";", .{s});
            for (c.sources) |s| try writer.print(" @source \"{s}\";", .{s});
            for (c.defines) |s| try writer.print(" @define \"{s}\";", .{s});
            for (c.flags) |s| try writer.print(" @flags \"{s}\";", .{s});
            try writer.writeAll(" }");
        },
        .library_decl => |l| {
            try writeName(l.name, l.is_raw, writer);
            try writer.print(" :: @library \"{s}\"", .{l.lib_name});
        },
        .framework_decl => |f| try writer.print("@framework \"{s}\"", .{f.name}),
        .scope_decl => |s| {
            try writeName(s.name, s.is_raw, writer);
            try writer.writeAll(" :: scope {");
            for (s.decls) |decl| {
                try writer.writeByte(' ');
                try printStatement(decl, writer);
            }
            try writer.writeAll(" }");
        },
        .spread_decl => |s| {
            try writer.writeAll("..");
            try emit(s.source, Level.postfix, writer);
        },
        .ufcs_alias => |u| {
            try writeName(u.name, u.is_raw, writer);
            try writer.writeAll(" :: ufcs ");
            try writer.writeAll(u.target);
        },
        .type_expr => |t| {
            if (t.is_this) {
                try writer.writeAll("@This()");
                return;
            }
            switch (t.binder) {
                .none => try writeQualifiedName(t.name, t.qualifier_is_raw, t.is_raw, writer),
                .sigil => {
                    try writer.writeByte('$');
                    try writer.writeAll(t.name);
                },
                .kind => try writer.writeAll("Type"),
            }
            for (t.protocol_constraints) |bound| {
                try writer.writeByte('/');
                try emit(bound, Level.open, writer);
            }
        },
        .error_type_expr => |e| {
            try writer.writeByte('!');
            if (e.empty_set) try writer.writeAll("error {}");
            if (e.binder) try writer.writeByte('$');
            if (e.operands.len > 1) try writer.writeByte('(');
            for (e.operands, 0..) |set, i| {
                if (i > 0) try writer.writeAll(" | ");
                try writer.writeAll(set);
            }
            if (e.operands.len > 1) try writer.writeByte(')');
        },
        .pointer_type_expr => |p| {
            try writer.writeByte('*');
            try emit(p.pointee_type, Level.open, writer);
        },
        .optional_type_expr => |o| {
            // `??` and `?!` lex as one token each.
            try writer.writeAll(switch (o.inner_type.data) {
                .optional_type_expr, .error_type_expr => "? ",
                else => "?",
            });
            try emit(o.inner_type, Level.open, writer);
        },
        .slice_type_expr => |s| {
            try writer.writeByte('[');
            try printSentinel(s.sentinel, writer);
            try writer.writeByte(']');
            try emit(s.element_type, Level.open, writer);
        },
        .many_pointer_type_expr => |m| {
            try writer.writeAll("[*");
            try printSentinel(m.sentinel, writer);
            try writer.writeByte(']');
            try emit(m.element_type, Level.open, writer);
        },
        .array_type_expr => |a| {
            try writer.writeByte('[');
            if (a.length) |len| try emit(len, Level.open, writer) else try writer.writeByte('_');
            try printSentinel(a.sentinel, writer);
            try writer.writeByte(']');
            try emit(a.element_type, Level.open, writer);
        },
        .parameterized_type_expr => |p| {
            try writeQualifiedName(p.name, p.qualifier_is_raw, p.is_raw, writer);
            try writer.writeByte('(');
            for (p.args, 0..) |arg, i| {
                if (i > 0) try writer.writeAll(", ");
                try emit(arg, Level.open, writer);
            }
            try writer.writeByte(')');
        },
        .tuple_type_expr => |t| try printResultList(t.field_types, t.field_names, null, writer),
        .return_type_expr => |r| try printResultList(r.field_types, r.field_names, r.field_defaults, writer),
        .function_type_expr => |f| {
            try printTypeParamList(f.param_types, f.param_names, writer);
            if (f.is_c_variadic) {
                if (f.param_types.len > 0) try writer.writeAll(", ");
                try writer.writeAll("...");
            }
            try writer.writeAll(") -> ");
            if (f.return_type) |rt| try emit(rt, Level.open, writer) else try writer.writeAll("void");
            try printAbi(f.abi, writer);
        },
        .bound_alternatives => |ba| for (ba.alternatives, 0..) |alt, i| {
            if (i > 0) try writer.writeAll(" | ");
            try emit(alt, Level.open, writer);
        },
        .closure_type_expr => |c| {
            try writer.writeAll("Closure");
            try printTypeParamList(c.param_types, c.param_names, writer);
            if (c.pack_name) |pack| {
                if (c.param_types.len > 0) try writer.writeAll(", ");
                try writer.writeAll(if (c.pack_sigil) "..$" else "..");
                try writer.writeAll(pack);
                if (c.pack_projection) |proj| {
                    try writer.writeByte('.');
                    try writer.writeAll(proj);
                }
            }
            try writer.writeByte(')');
            if (c.return_type) |rt| {
                try writer.writeAll(" -> ");
                try emit(rt, Level.open, writer);
            }
        },
        .struct_decl => |sd| {
            if (!isAnonymous(sd.name)) {
                try writeName(sd.name, sd.is_raw, writer);
                try writer.writeAll(" :: ");
            }
            try printStructBody(&sd, writer);
        },
        .union_decl => |ud| {
            if (!isAnonymous(ud.name)) {
                try writeName(ud.name, ud.is_raw, writer);
                try writer.writeAll(" :: ");
            }
            try writer.writeAll("union {");
            for (ud.field_names, ud.field_types) |name, ft| {
                try writer.writeByte(' ');
                // The parser names a union's anonymous struct member itself.
                if (!std.mem.startsWith(u8, name, "__anon_")) {
                    try writer.writeAll(name);
                    try writer.writeAll(": ");
                    try emit(ft, Level.open, writer);
                } else {
                    try printStructBody(&ft.data.struct_decl, writer);
                }
                try writer.writeByte(';');
            }
            try writer.writeAll(" }");
        },
        .enum_decl => |ed| {
            if (!isAnonymous(ed.name)) {
                try writeName(ed.name, ed.is_raw, writer);
                try writer.writeAll(" :: ");
            }
            try writer.writeAll("enum ");
            if (ed.is_flags) try writer.writeAll("flags ");
            if (ed.backing_type) |bt| {
                try emit(bt, Level.open, writer);
                try writer.writeByte(' ');
            }
            try writer.writeByte('{');
            for (ed.variant_names, 0..) |name, i| {
                try writer.writeByte(' ');
                try writeMemberName(name, writer);
                if (i < ed.variant_values.len) if (ed.variant_values[i]) |v| {
                    try writer.writeAll(" = ");
                    try emit(v, Level.open, writer);
                };
                if (i < ed.variant_types.len) if (ed.variant_types[i]) |vt| {
                    try writer.writeAll(": ");
                    try emit(vt, Level.open, writer);
                };
                if (i < ed.variant_defaults.len) if (ed.variant_defaults[i]) |d| {
                    try writer.writeAll(" = ");
                    try emit(d, Level.open, writer);
                };
                try writer.writeByte(';');
            }
            if (ed.else_name) |name| {
                try writer.writeByte(' ');
                try writeMemberName(name, writer);
                try writer.writeAll(" = else;");
            }
            try writer.writeAll(" }");
        },
        .error_set_decl => |d| {
            if (!isAnonymous(d.name)) {
                try writeName(d.name, d.is_raw, writer);
                try writer.writeAll(" :: ");
            }
            try writer.writeAll("error {");
            for (d.tag_names, 0..) |tag, i| {
                try writer.writeAll(if (i == 0) " " else "; ");
                try writeMemberName(tag, writer);
                const payload = if (i < d.tag_types.len) d.tag_types[i] else null;
                if (payload) |p| {
                    try writer.writeAll(": ");
                    try emit(p, Level.open, writer);
                }
            }
            if (d.tag_names.len > 0) try writer.writeByte(' ');
            try writer.writeByte('}');
        },
        .protocol_decl => |pd| {
            try writeName(pd.name, pd.is_raw, writer);
            try writer.writeAll(" :: ");
            try writer.writeAll(switch (pd.kind) {
                .constraint => "constraint",
                .erased => "interface",
            });
            if (pd.type_params.len > 0) {
                try writer.writeByte('(');
                for (pd.type_params, 0..) |tp, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try writer.writeAll(tp.name);
                    try writer.writeAll(": ");
                    try emit(tp.constraint, Level.open, writer);
                }
                try writer.writeByte(')');
            }
            try printRequiredMethods(pd.methods, writer);
        },
        .open_set_decl => |os| {
            try writeName(os.name, os.is_raw, writer);
            try writer.writeAll(" :: ");
            try writer.writeAll(contracts.open_set_head);
            try writer.writeByte('(');
            try emit(os.options orelse return error.UnsupportedNode, Level.open, writer);
            try writer.writeByte(')');
            try printRequiredMethods(os.methods, writer);
        },
        .runtime_class_decl => |rc| try printRuntimeClass(&rc, writer),
        .impl_block => |ib| {
            try writer.writeAll("impl ");
            if (ib.protocol_fn_type) |ft| {
                try emit(ft, Level.open, writer);
            } else {
                try writer.writeAll(ib.protocol_name);
                if (ib.protocol_type_args.len > 0) {
                    try writer.writeByte('(');
                    for (ib.protocol_type_args, 0..) |arg, i| {
                        if (i > 0) try writer.writeAll(", ");
                        try emit(arg, Level.open, writer);
                    }
                    try writer.writeByte(')');
                }
            }
            try writer.writeAll(" for ");
            if (ib.target_type_expr) |te| {
                try emit(te, Level.open, writer);
            } else {
                try writeQualifiedName(ib.target_type, ib.target_qualifier_is_raw, ib.target_is_raw, writer);
                if (ib.target_type_params.len > 0) {
                    try writer.writeByte('(');
                    for (ib.target_type_params, 0..) |tp, i| {
                        if (i > 0) try writer.writeAll(", ");
                        try writer.writeByte('$');
                        try writer.writeAll(tp.name);
                    }
                    try writer.writeByte(')');
                }
            }
            try writer.writeAll(" {");
            for (ib.methods) |m| {
                try writer.writeByte(' ');
                try printStatement(m, writer);
            }
            try writer.writeAll(" }");
        },
    }
}

/// Print `node` in the operand slot of a postfix operator. Only a dot-led
/// postfix continues past a juxtaposition's `}`.
fn emitObject(node: *const Node, dot_led: bool, writer: Writer) anyerror!void {
    if (node.data == .juxtaposition and !dot_led) {
        try writer.writeByte('(');
        try emitBare(node, writer);
        try writer.writeByte(')');
        return;
    }
    try emit(node, Level.postfix, writer);
}

/// An `if`, `inline` before it where `inline_prefix`. Each `else if` of an
/// `inline if` is selected at compile time as the head is, and takes no
/// `inline` of its own.
fn printIf(ie: *const ast.IfExpr, inline_prefix: bool, writer: Writer) anyerror!void {
    if (inline_prefix) try writer.writeAll("inline ");
    try writer.writeAll("if ");
    if (ie.binding_name) |name| {
        try writeName(name, ie.binding_is_raw, writer);
        try writer.writeAll(" := ");
        try printHeader(ie.condition, Level.open, writer);
    } else {
        try printHeader(ie.condition, Level.logical_or, writer);
    }
    if (ie.is_inline) {
        try writer.writeAll(" then ");
        try emit(ie.then_branch, Level.logical_or, writer);
    } else {
        try writer.writeByte(' ');
        try emitBare(ie.then_branch, writer);
    }
    const eb = ie.else_branch orelse return;
    try writer.writeAll(" else ");
    if (ie.is_comptime and eb.data == .if_expr) {
        try printIf(&eb.data.if_expr, false, writer);
    } else if (ie.is_inline) {
        try emit(eb, Level.open, writer);
    } else {
        try emitBare(eb, writer);
    }
}

/// Print a statement header's expression (`if`, `while`, `for`, `match`,
/// `push`): the brace group at the header's own depth opens the body, so an
/// expression holding a juxtaposition or ending in a block form is
/// parenthesized whole.
fn printHeader(node: *const Node, min: u8, writer: Writer) anyerror!void {
    if (level(node) < min or level(node) == Level.open or holdsJuxtaposition(node)) {
        try writer.writeByte('(');
        try emitBare(node, writer);
        try writer.writeByte(')');
    } else {
        try emitBare(node, writer);
    }
}

fn holdsJuxtaposition(node: *const Node) bool {
    if (node.data == .juxtaposition) return true;
    switch (node.data) {
        inline else => |payload| return valueHoldsJuxtaposition(@TypeOf(payload), payload),
    }
}

fn valueHoldsJuxtaposition(comptime T: type, value: T) bool {
    if (comptime !ast.holdsNode(T)) return false;
    switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .one => return holdsJuxtaposition(value),
            .slice => {
                for (value) |elem| if (valueHoldsJuxtaposition(p.child, elem)) return true;
                return false;
            },
            else => return false,
        },
        .optional => |o| return if (value) |inner| valueHoldsJuxtaposition(o.child, inner) else false,
        .@"struct" => |s| {
            inline for (s.fields) |f| if (valueHoldsJuxtaposition(f.type, @field(value, f.name))) return true;
            return false;
        },
        .@"union" => switch (value) {
            inline else => |payload| return valueHoldsJuxtaposition(@TypeOf(payload), payload),
        },
        else => return false,
    }
}

/// A statement or declaration with the terminator its grammar takes: a block
/// form, a braced declaration and a function with a braced body end at their
/// `}` and take no `;`.
fn printStatement(node: *const Node, writer: Writer) anyerror!void {
    // A `|` opening a statement would read as a header or a closure statement.
    if (node.data == .lambda) {
        try writer.writeByte('(');
        try printNode(node, writer);
        try writer.writeByte(')');
    } else {
        try printNode(node, writer);
    }
    const terminated = switch (node.data) {
        .if_expr => |ie| !ie.is_inline,
        .match_expr, .while_expr, .for_expr, .block, .push_stmt, .jni_env_block => true,
        .fn_decl, .protocol_decl, .open_set_decl, .runtime_class_decl, .impl_block, .scope_decl => true,
        .struct_decl => |d| !isAnonymous(d.name),
        .union_decl => |d| !isAnonymous(d.name),
        .enum_decl => |d| !isAnonymous(d.name),
        .error_set_decl => |d| !isAnonymous(d.name),
        .defer_stmt => |d| d.expr.data == .block,
        else => false,
    };
    if (!terminated) try writer.writeByte(';');
}

/// The statements of a block, each preceded by a space.
fn printBlockStatements(block: *const Node, writer: Writer) anyerror!void {
    for (block.data.block.stmts) |stmt| {
        try writer.writeByte(' ');
        try printStatement(stmt, writer);
    }
}

/// `.{ |s| stmts }` — a self-trailing block and the name it binds.
fn printInitBlock(block: *const Node, binder: []const u8, writer: Writer) anyerror!void {
    try writer.writeAll(".{ |");
    try writer.writeAll(binder);
    try writer.writeByte('|');
    try printBlockStatements(block, writer);
    try writer.writeAll(" }");
}

fn printTupleElements(elements: []const ast.TupleElement, writer: Writer) anyerror!void {
    for (elements, 0..) |e, i| {
        if (i > 0) try writer.writeAll(", ");
        if (e.name) |name| {
            try writeLabel(name, writer);
            try writer.writeAll(" = ");
        }
        try emit(e.value, Level.open, writer);
    }
}

fn printEnv(env: []const ast.EnvField, writer: Writer) anyerror!void {
    try writer.writeAll(" _{");
    for (env, 0..) |field, i| {
        try writer.writeAll(if (i > 0) ", " else " ");
        try writeLabel(field.name, writer);
        try writer.writeAll(" = ");
        try emit(field.value, Level.open, writer);
    }
    try writer.writeAll(if (env.len > 0) " }" else "}");
}

fn writeEscapedString(s: []const u8, writer: Writer) anyerror!void {
    try writer.writeByte('"');
    for (s) |ch| switch (ch) {
        '\\' => try writer.writeAll("\\\\"),
        '"' => try writer.writeAll("\\\""),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        else => try writer.writeByte(ch),
    };
    try writer.writeByte('"');
}

fn writeRange(start_exclusive: bool, end_inclusive: bool, writer: Writer) anyerror!void {
    if (start_exclusive) try writer.writeByte('<');
    try writer.writeAll("..");
    if (end_inclusive) try writer.writeByte('=');
}

fn writeName(name: []const u8, is_raw: bool, writer: Writer) anyerror!void {
    if (is_raw) try writer.writeByte('`');
    try writer.writeAll(name);
}

/// A dotted type name, each part with its raw escape.
fn writeQualifiedName(name: []const u8, qualifier_is_raw: []const bool, is_raw: bool, writer: Writer) anyerror!void {
    var parts = std.mem.splitScalar(u8, name, '.');
    var i: usize = 0;
    while (parts.next()) |part| : (i += 1) {
        if (i > 0) try writer.writeByte('.');
        try writeName(part, if (i < qualifier_is_raw.len) qualifier_is_raw[i] else is_raw, writer);
    }
}

/// A label (`name = value` in a literal, an argument list or an env): a
/// keyword stands there only as its raw spelling.
fn writeLabel(name: []const u8, writer: Writer) anyerror!void {
    try writeName(name, token.getKeyword(name) != null, writer);
}

/// A member's name: every keyword names a member bare except `inline`, which
/// heads an `inline if` there.
fn writeMemberName(name: []const u8, writer: Writer) anyerror!void {
    try writeName(name, std.mem.eql(u8, name, "inline"), writer);
}

/// The parser's name for a type expression that declares no name.
fn isAnonymous(name: []const u8) bool {
    return std.mem.eql(u8, name, "__anon");
}

fn printFloat(value: f64, writer: Writer) anyerror!void {
    var buf: [400]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{value});
    try writer.writeAll(text);
    // A float literal carries its point; `1` alone lexes as an integer.
    if (std.mem.indexOfScalar(u8, text, '.') == null) try writer.writeAll(".0");
}

fn printString(l: ast.StringLiteral, writer: Writer) anyerror!void {
    switch (l.form) {
        .quoted => {
            try writer.writeByte('"');
            try writer.writeAll(l.raw);
            try writer.writeByte('"');
        },
        // A `\\` line runs to the end of its source line.
        .lines => {
            var lines = std.mem.splitScalar(u8, l.raw, '\n');
            while (lines.next()) |line| {
                try writer.writeAll("\\\\");
                try writer.writeAll(line);
                try writer.writeByte('\n');
            }
        },
        // The heredoc's content ends at a line that opens with its delimiter,
        // so the delimiter is one no content line opens with.
        .heredoc => {
            var underscores: usize = 0;
            while (heredocLineOpensWith(l.raw, underscores)) underscores += 1;
            try writer.writeAll("@string END");
            try writer.splatByteAll('_', underscores);
            try writer.writeByte('\n');
            try writer.writeAll(l.raw);
            try writer.writeAll("END");
            try writer.splatByteAll('_', underscores);
        },
    }
}

/// A content line opens with `END` and `underscores` `_` that no identifier
/// character continues.
fn heredocLineOpensWith(content: []const u8, underscores: usize) bool {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const len = 3 + underscores;
        if (line.len < len or !std.mem.startsWith(u8, line, "END")) continue;
        if (std.mem.indexOfNone(u8, line[3..len], "_") != null) continue;
        if (line.len == len) return true;
        const c = line[len];
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return true;
    }
    return false;
}

fn printSentinel(sentinel: ?i64, writer: Writer) anyerror!void {
    if (sentinel) |s| try writer.print(":{d}", .{s});
}

fn printAbi(abi: ast.ABI, writer: Writer) anyerror!void {
    switch (abi) {
        .default => {},
        .c => try writer.writeAll(" @abi(.c)"),
        .win64 => try writer.writeAll(" @abi(.win64)"),
        .naked => try writer.writeAll(" @abi(.naked)"),
    }
}

fn printStorage(storage: ast.StorageAttrs, writer: Writer) anyerror!void {
    if (storage.alignment) |n| {
        try writer.writeAll(" @align(");
        try emit(n, Level.open, writer);
        try writer.writeByte(')');
    }
    if (storage.section) |section| try writer.print(" @section(\"{s}\")", .{section});
}

fn printLinkage(head: []const u8, lib: ?[]const u8, name: ?[]const u8, writer: Writer) anyerror!void {
    try writer.print(" {s}(", .{head});
    if (lib) |l| try writer.writeAll(l);
    if (name) |n| {
        if (lib != null) try writer.writeAll(", ");
        try writer.print("\"{s}\"", .{n});
    }
    try writer.writeByte(')');
}

/// `(T, U)` / `(x: T, y: U = d, !E)`: the error channel's name slot holds the
/// `!` placeholder, and its type prints the `!` itself.
fn printResultList(types: []const *Node, names: ?[]const []const u8, defaults: ?[]const ?*Node, writer: Writer) anyerror!void {
    try writer.writeByte('(');
    for (types, 0..) |ft, i| {
        if (i > 0) try writer.writeAll(", ");
        if (names) |n| {
            if (n[i].len > 0 and !std.mem.eql(u8, n[i], "!")) {
                try writer.writeAll(n[i]);
                try writer.writeAll(": ");
            }
        }
        try emit(ft, Level.open, writer);
        if (defaults) |d| {
            if (d[i]) |v| {
                try writer.writeAll(" = ");
                try emit(v, Level.open, writer);
            }
        }
    }
    try writer.writeByte(')');
}

/// The open paren and entries of a function or closure type's parameter list.
fn printTypeParamList(types: []const *Node, names: ?[]const ?[]const u8, writer: Writer) anyerror!void {
    try writer.writeByte('(');
    for (types, 0..) |pt, i| {
        if (i > 0) try writer.writeAll(", ");
        if (names) |n| if (n[i]) |name| {
            try writer.writeAll(name);
            try writer.writeAll(": ");
        };
        try emit(pt, Level.open, writer);
    }
}

fn printParams(params: []const ast.Param, writer: Writer) anyerror!void {
    for (params, 0..) |p, i| {
        if (i > 0) try writer.writeAll(", ");
        try printParam(p, writer);
    }
}

/// `name: T = d`, with the `..` of a variadic and the `$` of a compile-time
/// binding. A `|`-closed list ends a default at its `|`, so a default holding
/// one is parenthesized.
fn printParam(p: ast.Param, writer: Writer) anyerror!void {
    if (p.is_variadic) try writer.writeAll("..");
    const kind_binder = p.type_expr.data == .type_expr and p.type_expr.data.type_expr.binder == .kind;
    if (p.is_comptime or p.is_pack or kind_binder) try writer.writeByte('$');
    try writeName(p.name, p.is_raw, writer);
    if (p.is_pack) {
        try writer.writeByte('/');
        try emit(p.type_expr, Level.postfix, writer);
    } else if (p.type_expr.data != .inferred_type) {
        try writer.writeAll(": ");
        try emit(p.type_expr, Level.open, writer);
    }
    if (p.default_expr) |d| {
        try writer.writeAll(" = ");
        try emit(d, Level.bit_or + 1, writer);
    }
}

fn printFnDecl(fd: *const ast.FnDecl, writer: Writer) anyerror!void {
    if (fd.is_ufcs) try writer.writeAll("ufcs ");
    try writer.writeByte('(');
    try printParams(fd.params, writer);
    if (fd.is_c_variadic) {
        if (fd.params.len > 0) try writer.writeAll(", ");
        try writer.writeAll("...");
    }
    try writer.writeByte(')');
    if (fd.return_type) |rt| {
        try writer.writeAll(" -> ");
        try emit(rt, Level.open, writer);
    }
    if (fd.is_get) try writer.writeAll(" @get");
    if (fd.is_set) try writer.writeAll(" @set");
    if (fd.llvm_intrinsic) |name| try writer.print(" @intrinsic(\"{s}\")", .{name});
    if (fd.cpu_require) |set| {
        try writer.writeByte(' ');
        try printCpuFeatureSet("@cpu.require", set, writer);
    }
    if (fd.cpu_enable) |set| {
        try writer.writeByte(' ');
        try printCpuFeatureSet("@cpu.enable", set, writer);
    }
    try printAbi(fd.abi, writer);
    try printStorage(fd.storage, writer);
    switch (fd.extern_export) {
        .none => {},
        .extern_ => try printLinkage("@extern", fd.extern_lib, fd.extern_name, writer),
        .export_ => try printLinkage("@export", fd.extern_lib, fd.extern_name, writer),
    }
    if (fd.extern_export == .extern_ or fd.body.data == .intrinsic_expr or fd.llvm_intrinsic != null) {
        try writer.writeByte(';');
    } else if (fd.is_arrow) {
        try writer.writeAll(" => ");
        try emit(fd.body.data.block.stmts[0], Level.open, writer);
        try writer.writeByte(';');
    } else {
        try writer.writeByte(' ');
        try emitBare(fd.body, writer);
    }
}

fn printCpuFeatureSet(head: []const u8, set: ast.CpuFeatureSet, writer: Writer) anyerror!void {
    try writer.writeAll(head);
    try writer.writeByte('(');
    for (set.features, 0..) |index, i| {
        if (i > 0) try writer.writeAll(", ");
        const f = cpu_features.features[index];
        try writer.print(".{s}.{s}", .{ @tagName(f.arch), f.sx_name });
    }
    try writer.writeByte(')');
}

fn printStructBody(sd: *const ast.StructDecl, writer: Writer) anyerror!void {
    if (sd.open_variant_of) |set| {
        try writer.print("{s}({s})", .{ contracts.open_variant_head, set });
    } else {
        try writer.writeAll("struct");
    }
    try printAbi(sd.abi, writer);
    if (sd.extern_lib) |lib| try writer.print(" @extern({s})", .{lib});
    if (sd.type_params.len > 0) {
        try writer.writeByte('(');
        for (sd.type_params, 0..) |tp, i| {
            if (i > 0) try writer.writeAll(", ");
            if (tp.is_variadic) try writer.writeAll("..");
            try writer.writeByte('$');
            try writer.writeAll(tp.name);
            try writer.writeAll(": ");
            try emit(tp.constraint, Level.open, writer);
            for (tp.protocol_constraints) |bound| {
                try writer.writeByte('/');
                try emit(bound, Level.open, writer);
            }
        }
        try writer.writeByte(')');
    }
    try writer.writeAll(" {");
    for (sd.field_names, 0..) |name, i| {
        try writer.writeByte(' ');
        if (i < sd.field_visibilities.len and sd.field_visibilities[i] == .private) try writer.writeAll("private ");
        if (sd.field_types[i]) |ft| {
            if (ft.data == .spread_expr) {
                try emit(ft, Level.open, writer);
            } else {
                try writeMemberName(name, writer);
                try writer.writeAll(": ");
                try emit(ft, Level.open, writer);
            }
            if (sd.field_defaults[i]) |d| {
                try writer.writeAll(" = ");
                try emit(d, Level.open, writer);
            }
        } else {
            try writeMemberName(name, writer);
            try writer.writeAll(" := ");
            try emit(sd.field_defaults[i].?, Level.open, writer);
        }
        try writer.writeByte(';');
    }
    for (sd.constants) |c| {
        try writer.writeByte(' ');
        try printStatement(c, writer);
    }
    for (sd.methods) |m| {
        try writer.writeByte(' ');
        try printStatement(m, writer);
    }
    try writer.writeAll(" }");
}

/// The `{ name :: (self: *Self, p: T = d) -> R; … }` body of a protocol or
/// open set: the receiver is stored as its form alone.
fn printRequiredMethods(methods: []const ast.ProtocolMethodDecl, writer: Writer) anyerror!void {
    try writer.writeAll(" {");
    for (methods) |m| {
        try writer.writeByte(' ');
        try writeMemberName(m.name, writer);
        try writer.writeAll(" :: (self: ");
        try writer.writeAll(if (m.receiver_is_pointer) "*Self" else "Self");
        for (m.param_names, m.params, 0..) |name, ty, i| {
            try writer.writeAll(", ");
            if (i < m.param_name_is_raw.len) try writeName(name, m.param_name_is_raw[i], writer) else try writer.writeAll(name);
            try writer.writeAll(": ");
            try emit(ty, Level.open, writer);
            if (i < m.param_defaults.len) if (m.param_defaults[i]) |d| {
                try writer.writeAll(" = ");
                try emit(d, Level.open, writer);
            };
        }
        try writer.writeByte(')');
        if (m.return_type) |rt| {
            try writer.writeAll(" -> ");
            try emit(rt, Level.open, writer);
        }
        if (m.default_body) |body| {
            try writer.writeByte(' ');
            try emitBare(body, writer);
        } else {
            try writer.writeByte(';');
        }
    }
    try writer.writeAll(" }");
}

fn printRuntimeClass(rc: *const ast.RuntimeClassDecl, writer: Writer) anyerror!void {
    try writeName(rc.name, rc.is_raw, writer);
    try writer.writeAll(" :: ");
    try writer.writeAll(switch (rc.runtime) {
        .jni_class => contracts.jni_class_head,
        .jni_interface => contracts.jni_interface_head,
        .objc_class => contracts.objc_class_head,
        .objc_protocol => contracts.objc_protocol_head,
        .swift_class => contracts.swift_class_head,
        .swift_struct => contracts.swift_struct_head,
        .swift_protocol => contracts.swift_protocol_head,
    });
    try writer.print("(\"{s}\"", .{rc.runtime_path});
    var implements_open = false;
    for (rc.members) |member| switch (member) {
        .extends => |alias| try writer.print(", extends = {s}", .{alias}),
        .implements => |alias| {
            try writer.writeAll(if (implements_open) ", " else ", implements = .[");
            implements_open = true;
            try writer.writeAll(alias);
        },
        else => {},
    };
    if (implements_open) try writer.writeByte(']');
    if (rc.is_main) try writer.writeAll(", main = true");
    try writer.writeByte(')');
    if (rc.is_extern) try writer.writeAll(" @extern()");
    try writer.writeAll(" {");
    for (rc.members) |member| switch (member) {
        .extends, .implements => {},
        .field => |f| {
            try writer.writeByte(' ');
            try writer.writeAll(f.name);
            try writer.writeAll(": ");
            if (f.is_property) {
                try writer.writeAll(contracts.objc_property_head);
                try writer.writeByte('(');
                try emit(f.field_type, Level.open, writer);
                for (f.property_modifiers) |m| try printPropertyModifier(m, writer);
                try writer.writeByte(')');
            } else {
                try emit(f.field_type, Level.open, writer);
            }
            try writer.writeByte(';');
        },
        .method => |m| {
            try writer.writeByte(' ');
            try writer.writeAll(m.name);
            try writer.writeAll(" :: (");
            for (m.param_names, m.params, 0..) |name, ty, i| {
                if (i > 0) try writer.writeAll(", ");
                if (i < m.param_name_is_raw.len) try writeName(name, m.param_name_is_raw[i], writer) else try writer.writeAll(name);
                try writer.writeAll(": ");
                try emit(ty, Level.open, writer);
            }
            try writer.writeByte(')');
            if (m.return_type) |rt| {
                try writer.writeAll(" -> ");
                try emit(rt, Level.open, writer);
            }
            if (m.selector_override) |sel| try writer.print(" {s}(selector = \"{s}\")", .{ contracts.objc_method_head, sel });
            if (m.jni_descriptor_override) |desc| try writer.print(" {s}(descriptor = \"{s}\")", .{ contracts.jni_method_head, desc });
            if (m.jni_annotation) |ann| try writer.print(" {s}(annotation = \"{s}\")", .{ contracts.jni_method_head, ann });
            if (m.body) |body| {
                try writer.writeByte(' ');
                try emitBare(body, writer);
            } else {
                try writer.writeByte(';');
            }
        },
    };
    try writer.writeAll(" }");
}

/// `@ObjcProperty` keeps each modifier's value alone: ownership and access
/// values are disjoint words, and `atomic` is stored as its reading.
fn printPropertyModifier(modifier: []const u8, writer: Writer) anyerror!void {
    try writer.writeAll(", ");
    if (std.mem.eql(u8, modifier, "atomic")) return writer.writeAll("atomic = true");
    if (std.mem.eql(u8, modifier, "nonatomic")) return writer.writeAll("atomic = false");
    if (std.mem.eql(u8, modifier, "getter") or std.mem.eql(u8, modifier, "setter")) return writer.print("{s} = \"\"", .{modifier});
    const access = std.mem.eql(u8, modifier, "readonly") or std.mem.eql(u8, modifier, "readwrite");
    try writer.print("{s} = {s}", .{ if (access) "access" else "ownership", modifier });
}
