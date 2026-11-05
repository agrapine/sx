//! Focused AST round-trip printer.
//!
//! Reconstructs sx source text from AST nodes. The scope is intentionally
//! narrow: it covers the declaration, type-expression, and error-handling
//! expression/statement node kinds the parser tests round-trip, and bails
//! loudly (`error.UnsupportedNode`) on anything else — so an unsupported node
//! can never be silently mis-printed (no silent arms).

const std = @import("std");
const ast = @import("ast.zig");

const Node = ast.Node;
const Writer = *std.Io.Writer;

/// Print a node back to source text. Routes declarations here, expressions /
/// statements to `printExpr`, and type expressions to `printType`.
pub fn printNode(node: *const Node, writer: Writer) anyerror!void {
    if (node.visibility == .private) try writer.writeAll("private ");
    switch (node.data) {
        .error_set_decl => |d| {
            try writer.writeAll(d.name);
            try writer.writeAll(" :: error {");
            for (d.tag_names, 0..) |tag, i| {
                try writer.writeAll(if (i == 0) " " else "; ");
                try writer.writeAll(tag);
                const payload = if (i < d.tag_types.len) d.tag_types[i] else null;
                if (payload) |p| {
                    try writer.writeAll(": ");
                    try printType(p, writer);
                }
            }
            if (d.tag_names.len > 0) try writer.writeByte(' ');
            try writer.writeByte('}');
        },
        else => try printExpr(node, writer),
    }
}

/// Print an expression or statement node back to source text.
pub fn printExpr(node: *const Node, writer: Writer) anyerror!void {
    switch (node.data) {
        .identifier => |id| try writer.writeAll(id.name),
        .enum_literal => |el| {
            try writer.writeByte('.');
            try writer.writeAll(el.name);
        },
        .int_literal => |l| try writer.print("{d}", .{l.value}),
        .bool_literal => |l| try writer.writeAll(if (l.value) "true" else "false"),
        .char_literal => |l| {
            try writer.writeByte('\'');
            try writer.writeAll(l.raw);
            try writer.writeByte('\'');
        },
        .string_literal => |l| switch (l.form) {
            .quoted => {
                try writer.writeByte('"');
                try writer.writeAll(l.raw);
                try writer.writeByte('"');
            },
            .lines => {
                var lines = std.mem.splitScalar(u8, l.raw, '\n');
                var first = true;
                while (lines.next()) |line| {
                    if (!first) try writer.writeByte('\n');
                    first = false;
                    try writer.writeAll("\\\\");
                    try writer.writeAll(line);
                }
            },
            // A heredoc's delimiter has no node to print from.
            .heredoc => return error.UnsupportedNode,
        },
        .call => |c| {
            try printExpr(c.callee, writer);
            try writer.writeByte('(');
            for (c.args, 0..) |arg, i| {
                if (i > 0) try writer.writeAll(", ");
                try printExpr(arg, writer);
            }
            try writer.writeByte(')');
        },
        .field_access => |fa| {
            try printExpr(fa.object, writer);
            try writer.writeByte('.');
            try writer.writeAll(fa.field);
        },
        .binary_op => |b| {
            const op_str = binaryOpStr(b.op) orelse return error.UnsupportedNode;
            try printExpr(b.lhs, writer);
            try writer.writeByte(' ');
            try writer.writeAll(op_str);
            try writer.writeByte(' ');
            try printExpr(b.rhs, writer);
        },
        .try_expr => |t| {
            if (t.parenthesized) try writer.writeByte('(');
            try writer.writeAll("try ");
            try printExpr(t.operand, writer);
            if (t.parenthesized) try writer.writeByte(')');
        },
        .catch_expr => |c| {
            try printExpr(c.operand, writer);
            try writer.writeAll(" catch");
            if (c.binding) |bnd| {
                try writer.writeAll(" |");
                try writer.writeAll(bnd);
                try writer.writeByte('|');
            }
            try writer.writeByte(' ');
            try printExpr(c.body, writer);
        },
        .match_expr => |m| try printMatch(m, writer),
        .raise_stmt => |r| {
            try writer.writeAll("raise ");
            try printExpr(r.tag, writer);
        },
        .return_stmt => |r| {
            try writer.writeAll("return");
            if (r.value) |v| {
                try writer.writeByte(' ');
                try printExpr(v, writer);
            }
        },
        .postfix_cast => |pc| {
            try printExpr(pc.operand, writer);
            try writer.writeAll(if (pc.is_optional_chain) "?.(" else ".(");
            try printType(pc.type_expr, writer);
            try writer.writeByte(')');
        },
        .juxtaposition => |jx| {
            try printExpr(jx.expr, writer);
            try writer.writeByte(' ');
            try printExpr(jx.block, writer);
        },
        .self_block => |sb| {
            try printExpr(sb.operand, writer);
            try writer.writeByte('.');
            try printExpr(sb.block, writer);
        },
        .block => |blk| {
            try writer.writeByte('{');
            for (blk.stmts) |stmt| {
                try writer.writeByte(' ');
                try printExpr(stmt, writer);
                try writer.writeByte(';');
            }
            try writer.writeAll(" }");
        },
        else => try printType(node, writer),
    }
}

fn printSentinel(sentinel: ?i64, writer: Writer) anyerror!void {
    if (sentinel) |s| try writer.print(":{d}", .{s});
}

/// Print a type-expression node back to source text.
pub fn printType(node: *const Node, writer: Writer) anyerror!void {
    switch (node.data) {
        .type_expr => |t| try writer.writeAll(t.name),
        .error_type_expr => |e| {
            try writer.writeByte('!');
            if (e.operands.len > 1) try writer.writeByte('(');
            for (e.operands, 0..) |set, i| {
                if (i > 0) try writer.writeAll(" | ");
                try writer.writeAll(set);
            }
            if (e.operands.len > 1) try writer.writeByte(')');
        },
        .pointer_type_expr => |p| {
            try writer.writeByte('*');
            try printType(p.pointee_type, writer);
        },
        .optional_type_expr => |o| {
            try writer.writeByte('?');
            try printType(o.inner_type, writer);
        },
        .slice_type_expr => |s| {
            try writer.writeByte('[');
            try printSentinel(s.sentinel, writer);
            try writer.writeByte(']');
            try printType(s.element_type, writer);
        },
        .many_pointer_type_expr => |m| {
            try writer.writeAll("[*");
            try printSentinel(m.sentinel, writer);
            try writer.writeByte(']');
            try printType(m.element_type, writer);
        },
        .array_type_expr => |a| {
            try writer.writeByte('[');
            try printExpr(a.length, writer);
            try printSentinel(a.sentinel, writer);
            try writer.writeByte(']');
            try printType(a.element_type, writer);
        },
        .parameterized_type_expr => |p| {
            try writer.writeAll(p.name);
            try writer.writeByte('(');
            for (p.args, 0..) |arg, i| {
                if (i > 0) try writer.writeAll(", ");
                try printExpr(arg, writer);
            }
            try writer.writeByte(')');
        },
        .tuple_type_expr => |t| {
            try writer.writeByte('(');
            for (t.field_types, 0..) |ft, i| {
                if (i > 0) try writer.writeAll(", ");
                try printType(ft, writer);
            }
            try writer.writeByte(')');
        },
        .return_type_expr => |r| {
            try writer.writeByte('(');
            for (r.field_types, 0..) |ft, i| {
                if (i > 0) try writer.writeAll(", ");
                // The error channel's name slot holds the `!` placeholder; its
                // type prints the `!` itself.
                if (r.field_names) |names| {
                    if (names[i].len > 0 and !std.mem.eql(u8, names[i], "!")) {
                        try writer.writeAll(names[i]);
                        try writer.writeAll(": ");
                    }
                }
                try printType(ft, writer);
                if (r.field_defaults) |defaults| {
                    if (defaults[i]) |d| {
                        try writer.writeAll(" = ");
                        try printExpr(d, writer);
                    }
                }
            }
            try writer.writeByte(')');
        },
        else => return error.UnsupportedNode,
    }
}

/// Print `match <subject> { case ... }`. Each arm body must be a one-statement
/// block (the common case); anything else bails loudly.
fn printMatch(m: ast.MatchExpr, writer: Writer) anyerror!void {
    try writer.writeAll("match ");
    try printExpr(m.subject, writer);
    try writer.writeAll(" {");
    for (m.arms) |arm| {
        try writer.writeByte(' ');
        if (arm.pattern) |pat| {
            try writer.writeAll("case ");
            try printExpr(pat, writer);
            try writer.writeAll(": ");
        } else {
            try writer.writeAll("else: ");
        }
        if (arm.capture) |name| {
            try writer.writeByte('|');
            try writer.writeAll(name);
            try writer.writeAll("| ");
        }
        if (arm.body.data != .block or arm.body.data.block.stmts.len != 1) {
            return error.UnsupportedNode;
        }
        try printExpr(arm.body.data.block.stmts[0], writer);
        try writer.writeByte(';');
    }
    try writer.writeAll(" }");
}

fn binaryOpStr(op: ast.BinaryOp.Op) ?[]const u8 {
    return switch (op) {
        .or_op => "or",
        .and_op => "and",
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .eq => "==",
        .neq => "!=",
        .lt => "<",
        .lte => "<=",
        .gt => ">",
        .gte => ">=",
        else => null,
    };
}
