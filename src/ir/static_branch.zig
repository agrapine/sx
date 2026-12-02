//! The outcome of a condition that is decided before the program runs: a
//! `bool` literal, and a `@cpu.has` that names a feature of another
//! architecture than the target's (false), through `!`, `and`, `or`, and a
//! comparison with `true` or `false`. Lowering lowers only the taken branch
//! of such a condition, and each pass that walks branches walks that branch
//! only.
const ast = @import("../ast.zig");
const cpu_features = @import("../cpu_features.zig");

const Node = ast.Node;
const Arch = cpu_features.Arch;

/// The outcome of `cond` on a target of architecture `target`, or null when
/// the running program decides it.
pub fn staticBranchOutcome(cond: *const Node, target: ?Arch) ?bool {
    switch (cond.data) {
        .bool_literal => |b| return b.value,
        .cpu_has => |set| {
            const arch = target orelse return null;
            for (set.features) |index| {
                if (cpu_features.features[index].arch != arch) return false;
            }
            return null;
        },
        .unary_op => |u| {
            if (u.op != .not) return null;
            return !(staticBranchOutcome(u.operand, target) orelse return null);
        },
        .binary_op => |b| switch (b.op) {
            .and_op, .or_op => {
                const lhs = staticBranchOutcome(b.lhs, target) orelse return null;
                if (lhs == (b.op == .or_op)) return lhs;
                return staticBranchOutcome(b.rhs, target);
            },
            .eq, .neq => {
                const lit, const operand = if (b.rhs.data == .bool_literal)
                    .{ b.rhs.data.bool_literal.value, b.lhs }
                else if (b.lhs.data == .bool_literal)
                    .{ b.lhs.data.bool_literal.value, b.rhs }
                else
                    return null;
                if (operand.data == .bool_literal) return null;
                const value = staticBranchOutcome(operand, target) orelse return null;
                return (value == lit) == (b.op == .eq);
            },
            else => return null,
        },
        else => return null,
    }
}

/// The branch of an `if` that runs when its condition is `outcome`: the
/// `else` branch, or null for a false condition with no `else`.
pub fn takenBranch(ie: ast.IfExpr, outcome: bool) ?*const Node {
    return if (outcome) ie.then_branch else ie.else_branch;
}

/// True when control never leaves `stmt` to the statement after it, as far
/// as `staticBranchOutcome` decides: a `return`, a `raise`, a `break`, a
/// `continue`, a block that holds one, and an `if` whose taken branch does.
pub fn staticallyDiverges(stmt: *const Node, target: ?Arch) bool {
    return switch (stmt.data) {
        .return_expr, .raise_expr, .break_expr, .continue_expr => true,
        .block => |b| for (b.stmts) |s| {
            if (staticallyDiverges(s, target)) break true;
        } else false,
        .if_expr => |ie| blk: {
            const outcome = staticBranchOutcome(ie.condition, target) orelse break :blk false;
            const taken = takenBranch(ie, outcome) orelse break :blk false;
            break :blk staticallyDiverges(taken, target);
        },
        else => false,
    };
}
