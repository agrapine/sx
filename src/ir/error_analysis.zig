const std = @import("std");
const ast = @import("../ast.zig");
const lower = @import("lower.zig");
const lower_decl = @import("lower/decl.zig");
const lower_juxtaposition = @import("lower/juxtaposition.zig");
const generics = @import("generics.zig");
const imports = @import("../imports.zig");

const Node = ast.Node;
const Lowering = lower.Lowering;
const TypeId = @import("types.zig").TypeId;

/// The converged error-analysis facts lowering consumes: each pure-failable
/// function's inferred error-tag set, and each bare-`!` closure SHAPE's
/// inferred set. The backing maps live on `Lowering` (the facade writes
/// `self.l.*`); `facts()` returns a view over them.
pub const ErrorFacts = struct {
    inferred_error_sets: std.AutoHashMap(imports.DeclId, []const u32),
    shape_inferred_sets: std.StringHashMap([]const u32),
};

/// Whole-program error-set convergence. Owns the fix-point traversals that
/// converge inferred `!` error sets (`convergeInferredErrorSets`) and bare-`!` closure-shape sets
/// (`convergeClosureShapeSets`), plus the AST collectors that feed them.
///
/// A `*Lowering` facade (like `CallResolver`/`ProtocolResolver`):
/// it reads the declaration facts + tag registry and writes the
/// `inferred_error_sets` / `shape_inferred_sets` maps that live on
/// `Lowering` (consumers read them there). The per-closure-literal contribution
/// (`recordClosureShape`) + its type/shape helpers stay in `Lowering`; this
/// module calls back for that and reaches its own `collectEscapes` via the
/// facade.
pub const ErrorAnalysis = struct {
    l: *Lowering,
    locals: ?*const LocalScope = null,
    /// The binding sources a collect has read. A source contributes the same
    /// escapes wherever it is named, so the collect reads it once.
    read: ?*std.AutoHashMapUnmanaged(*const Node, void) = null,

    const LocalScope = struct {
        preceding: []const *Node = &.{},
        loop: ?*const ast.ForExpr = null,
        payload: ?struct { name: []const u8, condition: *const Node } = null,
        arm: ?struct { capture: []const u8, pattern: ?*const Node, subject: *const Node } = null,
        caught: ?struct { name: []const u8, attempted: *const Node } = null,
        lambda: ?*const ast.Lambda = null,
        parent: ?*const LocalScope,
    };

    /// What a name binds: a typed value; the failure of an attempted failable
    /// — a `catch` handler's error, or a destructure's error slot; or an
    /// unannotated binding's initializer value. Each source is read in the
    /// scope it sees.
    const Binding = union(enum) {
        typed: TypeId,
        failure: Source,
        value: Source,

        const Source = struct { node: *const Node, scope: LocalScope };
    };

    /// The declarations a call may reach: `decl`, and `unnarrowed`, the ufcs
    /// a dot-call on an optional reaches where narrowing does not prove the
    /// receiver present.
    const Callees = struct {
        decl: *const ast.FnDecl,
        unnarrowed: ?*const ast.FnDecl = null,

        fn of(decl: ?*const ast.FnDecl) ?Callees {
            return .{ .decl = decl orelse return null };
        }
    };

    const FunctionAuthor = struct { id: imports.DeclId, name: []const u8, decl: *const ast.FnDecl };

    fn functionAuthors(self: ErrorAnalysis) []const FunctionAuthor {
        var names = std.AutoHashMap(imports.DeclId, []const u8).init(self.l.alloc);
        defer names.deinit();
        var spellings = self.l.program_index.nameIndex(.function).iterator();
        while (spellings.next()) |entry| {
            const slot = names.getOrPut(entry.value_ptr.*) catch @panic("out of memory");
            if (!slot.found_existing or std.mem.lessThan(u8, entry.key_ptr.*, slot.value_ptr.*)) slot.value_ptr.* = entry.key_ptr.*;
        }
        var authors = std.ArrayList(FunctionAuthor).empty;
        for (self.l.program_index.declarations().entries.items) |info| {
            const fd = Lowering.fnDeclOfRaw(info.ref orelse continue) orelse continue;
            authors.append(self.l.alloc, .{ .id = info.id, .name = names.get(info.id) orelse fd.name, .decl = fd }) catch @panic("out of memory");
        }
        return authors.toOwnedSlice(self.l.alloc) catch @panic("out of memory");
    }

    pub fn facts(self: ErrorAnalysis) ErrorFacts {
        return .{
            .inferred_error_sets = self.l.inferred_error_sets,
            .shape_inferred_sets = self.l.shape_inferred_sets,
        };
    }

    /// What a callee spelling selects: the declarations a call may reach, or
    /// an enum variant, which the call constructs and so reaches none.
    const Selection = union(enum) {
        callees: Callees,
        variant,

        fn of(callees: ?Callees) ?Selection {
            return .{ .callees = callees orelse return null };
        }
    };

    /// What a callee spelling selects, or null when it selects nothing.
    /// `target` is the type the site gives a `.name(…)` callee.
    fn calleeSelection(self: ErrorAnalysis, callee: *const Node, target: ?TypeId, enclosing_fd: ?*const ast.FnDecl) ?Selection {
        switch (callee.data) {
            .identifier => |id| return Selection.of(Callees.of(self.l.edgeCalleeDecl(id.name, self.l.current_source_file))),
            .enum_literal => |el| {
                // A `?E` target builds its payload.
                var ty = target orelse return null;
                while (self.optionalPayload(ty)) |payload| ty = payload;
                return self.memberSelection(ty, el.name);
            },
            .field_access => |fa| {
                if (!self.headIsBinding(enclosing_fd, fa.object)) switch (self.l.staticStructHead(fa.object)) {
                    .resolved => |owner_ty| if (self.l.methodSetIsKnown(owner_ty) or self.isVariant(owner_ty, fa.field))
                        return self.memberSelection(owner_ty, fa.field),
                    .ambiguous, .not_visible => return null,
                    .none => {},
                };
                if (fa.object.data == .identifier) {
                    const obj = fa.object.data.identifier.name;
                    if (self.bindingType(enclosing_fd, obj)) |ty| return Selection.of(self.receiverCallees(ty, fa.field));
                    if (self.qualifiedDecl(obj, fa.field)) |q| return .{ .callees = .{ .decl = q } };
                    return Selection.of(Callees.of(self.ufcsDecl(fa.field)));
                }
                return Selection.of(self.receiverCallees(self.receiverType(enclosing_fd, fa.object), fa.field));
            },
            else => return null,
        }
    }

    /// What `ty.name(…)` selects: `ty`'s method `name`, else the variant
    /// `name` of an enum `ty`.
    fn memberSelection(self: ErrorAnalysis, ty: TypeId, name: []const u8) ?Selection {
        if (self.l.plainStructMethod(ty, name)) |method| return .{ .callees = .{ .decl = method.fd } };
        return if (self.isVariant(ty, name)) .variant else null;
    }

    fn isVariant(self: ErrorAnalysis, ty: TypeId, name: []const u8) bool {
        if (ty.isBuiltin()) return false;
        return switch (self.l.module.types.get(ty)) {
            .@"enum" => |e| self.l.findVariantIndex(e.variants, name) != null,
            else => false,
        };
    }

    /// The value part of the return written on the body under collection: its
    /// closure literal's, else `fd`'s.
    fn resultType(self: ErrorAnalysis, fd: ?*const ast.FnDecl) ?TypeId {
        var scope = self.locals;
        while (scope) |current| : (scope = current.parent) {
            const lambda = current.lambda orelse continue;
            return self.l.returnValuePart(self.l.resolveType(lambda.return_type orelse return null));
        }
        return self.l.returnValuePart(self.declaredReturn(fd orelse return null) orelse return null);
    }

    /// A head rooted at a bound value is never a type or namespace.
    fn headIsBinding(self: ErrorAnalysis, fd: ?*const ast.FnDecl, head: *const Node) bool {
        var root = head;
        while (root.data == .field_access) root = root.data.field_access.object;
        const name = switch (root.data) {
            .identifier => |id| id.name,
            .type_expr => |te| te.name,
            else => return false,
        };
        return self.bindingType(fd, name) != null;
    }

    /// The escape a `try`ed or `return`ed call contributes: what each
    /// declaration the callee may reach contributes, the members of a callable
    /// binding's closed channel, or `dyn` when the callee names neither. A
    /// non-failable callee and a variant construction contribute no member.
    fn contributeCallee(self: ErrorAnalysis, call: ast.Call, target: ?TypeId, enclosing_fd: ?*const ast.FnDecl, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool) void {
        const callee = call.callee;
        if (self.calleeSelection(callee, target, enclosing_fd)) |selection| switch (selection) {
            .callees => |callees| {
                self.contributeReached(callees.decl, call, enclosing_fd, tags, edges, dyn);
                if (callees.unnarrowed) |ufcs| self.contributeReached(ufcs, call, enclosing_fd, tags, edges, dyn);
                return;
            },
            .variant => return,
        };
        if (callee.data == .identifier) {
            if (self.slotReturn(enclosing_fd, callee.data.identifier.name)) |ret| {
                const channel = self.l.errorChannelOf(ret) orelse return;
                if (!self.l.channelIsOpen(channel)) return self.contributeSet(channel, tags);
            }
        }
        dyn.* = true;
    }

    /// What a call contributes through `decl`, a declaration it reaches: an
    /// EDGE to `decl`, or the channel of the instance the call reaches when
    /// `decl`'s written channel names a binder. That channel is `dyn` when the
    /// arguments, read before body lowering, bind such a binder to no closed
    /// error set.
    fn contributeReached(self: ErrorAnalysis, decl: *const ast.FnDecl, call: ast.Call, enclosing_fd: ?*const ast.FnDecl, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool) void {
        const channel = Lowering.astChannelNode(decl.return_type) orelse {
            edges.append(self.l.alloc, decl) catch {};
            return;
        };
        const operands = channel.data.error_type_expr.operands;
        var args = std.ArrayList(*const Node).empty;
        defer args.deinit(self.l.alloc);
        const receiver = self.dotReceiver(call.callee, enclosing_fd);
        if (receiver) |r| args.append(self.l.alloc, r) catch @panic("out of memory");
        args.appendSlice(self.l.alloc, call.args) catch @panic("out of memory");
        var bindings = std.StringHashMap(TypeId).init(self.l.alloc);
        defer bindings.deinit();
        if (operands.len > 0) if (receiver) |r| self.putInstanceBindings(decl, call.callee.data.field_access.field, r, enclosing_fd, &bindings);
        const names_binder = for (operands) |op| {
            if (bindings.contains(op) or declaresBinder(decl, op)) break true;
        } else false;
        if (!names_binder) {
            edges.append(self.l.alloc, decl) catch {};
            return;
        }
        const explicit = self.l.genericResolver().typesPassedExplicitly(decl, args.items);
        for (decl.type_params) |tp| {
            if (bindings.contains(tp.name)) continue;
            const bound = self.argumentBinding(decl, args.items, explicit, tp.name, enclosing_fd) orelse continue;
            bindings.put(tp.name, bound) catch @panic("out of memory");
        }
        for (operands) |op| {
            if (!bindings.contains(op) and !declaresBinder(decl, op)) continue;
            const bound = bindings.get(op) orelse {
                dyn.* = true;
                return;
            };
            if (bound.isBuiltin() or self.l.module.types.get(bound) != .@"error" or self.l.channelIsOpen(bound)) {
                dyn.* = true;
                return;
            }
        }
        var scope = generics.installTypeBindings(self.l, bindings);
        defer scope.exit();
        const saved = self.l.lexicalContext();
        defer self.l.restoreLexicalContext(saved);
        self.l.setFunctionContext(decl);
        self.contributeChannel(self.l.resolveTypeWithBindings(channel), tags, dyn);
    }

    fn declaresBinder(decl: *const ast.FnDecl, name: []const u8) bool {
        for (decl.type_params) |tp| if (std.mem.eql(u8, tp.name, name)) return true;
        return false;
    }

    /// The instance bindings of `decl` when it is the method `method` of the
    /// generic instance `receiver` holds.
    fn putInstanceBindings(self: ErrorAnalysis, decl: *const ast.FnDecl, method: []const u8, receiver: *const Node, enclosing_fd: ?*const ast.FnDecl, bindings: *std.StringHashMap(TypeId)) void {
        const name = self.nominalName(self.receiverType(enclosing_fd, receiver)) orelse return;
        const gm = self.l.genericInstanceMethod(name, method) orelse return;
        if (gm.fd != decl) return;
        var it = gm.bindings.iterator();
        while (it.next()) |e| bindings.put(e.key_ptr.*, e.value_ptr.*) catch @panic("out of memory");
    }

    /// The type the arguments of a call bind `decl`'s binder `name` to.
    /// `args` are in declaration order, and a type slot takes an argument only
    /// when the call spells its type arguments.
    fn argumentBinding(self: ErrorAnalysis, decl: *const ast.FnDecl, args: []const *const Node, explicit: bool, name: []const u8, enclosing_fd: ?*const ast.FnDecl) ?TypeId {
        const resolver = self.l.genericResolver();
        var index: usize = 0;
        for (decl.params) |*param| {
            if (index >= args.len) return null;
            const arg = args[index];
            if (resolver.declaresTypeSlot(decl, param)) {
                if (!explicit) continue;
                index += 1;
                if (std.mem.eql(u8, param.name, name) and resolver.argBindsType(arg)) return self.l.resolveTypeArg(arg);
                continue;
            }
            index += 1;
            if (!self.l.matchTypeParam(param.type_expr, name)) continue;
            const read = self.receiverType(enclosing_fd, arg);
            const arg_ty = if (read == .unresolved) self.l.bareFnNameSignature(arg) orelse continue else read;
            if (self.l.extractTypeParam(param.type_expr, arg_ty, name)) |bound| return bound;
        }
        return null;
    }

    /// The receiver a dot-call passes as its first argument: the object of a
    /// `.method(…)` callee that names no type or namespace.
    fn dotReceiver(self: ErrorAnalysis, callee: *const Node, enclosing_fd: ?*const ast.FnDecl) ?*const Node {
        if (callee.data != .field_access) return null;
        const fa = callee.data.field_access;
        if (!self.headIsBinding(enclosing_fd, fa.object)) switch (self.l.staticStructHead(fa.object)) {
            .resolved, .ambiguous, .not_visible => return null,
            .none => {},
        };
        if (fa.object.data == .identifier and self.bindingType(enclosing_fd, fa.object.data.identifier.name) == null and
            self.qualifiedDecl(fa.object.data.identifier.name, fa.field) != null) return null;
        return fa.object;
    }

    fn contributeSet(self: ErrorAnalysis, set: TypeId, tags: *std.ArrayList(u32)) void {
        for (self.l.module.types.get(set).@"error".tags) |t| {
            if (!Lowering.containsTag(tags.items, t)) tags.append(self.l.alloc, t) catch {};
        }
    }

    /// `raise VALUE` contributes VALUE's static channel, and a failure VALUE
    /// holds is read through its attempt.
    fn contributeRaisedValue(self: ErrorAnalysis, value: *const Node, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool, enclosing_fd: ?*const ast.FnDecl) void {
        switch (value.data) {
            .identifier => |id| if (self.nameBinding(enclosing_fd, id.name)) |b| {
                var source = self;
                switch (b) {
                    .typed => |ty| return self.contributeChannel(ty, tags, dyn),
                    .failure, .value => |s| {
                        if ((self.read.?.getOrPut(self.l.alloc, s.node) catch @panic("out of memory")).found_existing) return;
                        source.locals = &s.scope;
                        if (b == .failure) return source.contributeAttempt(s.node, tags, edges, dyn, enclosing_fd);
                        return source.contributeRaisedValue(s.node, tags, edges, dyn, enclosing_fd);
                    },
                }
            },
            .call => {
                const ty = self.receiverType(enclosing_fd, value);
                if (self.errorSlot(enclosing_fd, value, ty) == 0) return self.contributeAttempt(value, tags, edges, dyn, enclosing_fd);
                return self.contributeChannel(ty, tags, dyn);
            },
            .block => |b| {
                // A block with no value holds no failure.
                if (!b.produces_value or b.stmts.len == 0) return;
                const scope = LocalScope{ .preceding = b.stmts[0 .. b.stmts.len - 1], .parent = self.locals };
                var nested = self;
                nested.locals = &scope;
                return nested.contributeRaisedValue(b.stmts[b.stmts.len - 1], tags, edges, dyn, enclosing_fd);
            },
            .if_expr => |ie| if (ie.else_branch) |eb| {
                const scope = payloadScope(ie.binding_name, ie.condition, self.locals);
                var nested = self;
                nested.locals = &scope;
                nested.contributeRaisedValue(ie.then_branch, tags, edges, dyn, enclosing_fd);
                return self.contributeRaisedValue(eb, tags, edges, dyn, enclosing_fd);
            },
            .match_expr => |me| {
                for (me.arms) |arm| {
                    const scope = armScope(arm, me.subject, self.locals);
                    var nested = self;
                    nested.locals = &scope;
                    nested.contributeRaisedValue(arm.body, tags, edges, dyn, enclosing_fd);
                }
                return;
            },
            // Every other form raises its value's static channel.
            .root,
            .fn_decl,
            .int_literal,
            .float_literal,
            .bool_literal,
            .string_literal,
            .char_literal,
            .enum_literal,
            .binary_op,
            .chained_comparison,
            .unary_op,
            .field_access,
            .match_arm,
            .const_decl,
            .var_decl,
            .assignment,
            .multi_assign,
            .destructure_decl,
            .enum_decl,
            .struct_decl,
            .struct_literal,
            .union_decl,
            .error_set_decl,
            .lambda,
            .type_expr,
            .param,
            .defer_stmt,
            .push_stmt,
            .comptime_expr,
            .error_directive,
            .insert_expr,
            .return_expr,
            .import_decl,
            .namespace_decl,
            .scope_decl,
            .spread_decl,
            .array_type_expr,
            .slice_type_expr,
            .array_literal,
            .parameterized_type_expr,
            .index_expr,
            .slice_expr,
            .pointer_type_expr,
            .many_pointer_type_expr,
            .optional_type_expr,
            .error_type_expr,
            .raise_expr,
            .try_expr,
            .catch_expr,
            .caller_site,
            .pack_index_type_expr,
            .comptime_pack_ref,
            .force_unwrap,
            .null_coalesce,
            .deref_expr,
            .postfix_cast,
            .null_literal,
            .while_expr,
            .for_expr,
            .spread_expr,
            .named_arg,
            .trailing_block,
            .juxtaposition,
            .self_block,
            .break_expr,
            .continue_expr,
            .undef_literal,
            .default_value,
            .inferred_type,
            .intrinsic_expr,
            .library_decl,
            .framework_decl,
            .function_type_expr,
            .closure_type_expr,
            .tuple_type_expr,
            .return_type_expr,
            .tuple_literal,
            .ufcs_alias,
            .c_import_decl,
            .protocol_decl,
            .open_set_decl,
            .impl_block,
            .ffi_intrinsic_call,
            .runtime_class_decl,
            .jni_env_block,
            .asm_expr,
            .asm_global,
            .context_extend_decl,
            => {},
        }
        self.contributeChannel(self.receiverType(enclosing_fd, value), tags, dyn);
    }

    /// The static channel of a value of type `ty`: none for a diverging arm,
    /// `dyn` when the channel has no static member set.
    fn contributeChannel(self: ErrorAnalysis, ty: TypeId, tags: *std.ArrayList(u32), dyn: *bool) void {
        if (ty == .noreturn) return;
        const channel = self.l.raisedChannel(ty) orelse {
            dyn.* = true;
            return;
        };
        if (self.l.channelIsOpen(channel)) dyn.* = true else self.contributeSet(channel, tags);
    }

    /// What an attempted failable fails with.
    fn contributeAttempt(self: ErrorAnalysis, node: *const Node, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool, enclosing_fd: ?*const ast.FnDecl) void {
        if (self.madeCall(node)) |call| return self.contributeCallee(call, null, enclosing_fd, tags, edges, dyn);
        switch (node.data) {
            .try_expr => |te| self.contributeAttempt(te.operand, tags, edges, dyn, enclosing_fd),
            // A `try { … }` boundary fails with the escapes inside it.
            .block => self.collectErrorSites(node, tags, edges, dyn, enclosing_fd),
            // A `??` chain fails with its last operand.
            .null_coalesce => |nc| self.contributeAttempt(nc.rhs, tags, edges, dyn, enclosing_fd),
            else => dyn.* = true,
        }
    }

    /// The call `node` makes: the call itself, or the head call its brace
    /// group fuses onto.
    fn madeCall(self: ErrorAnalysis, node: *const Node) ?ast.Call {
        return switch (node.data) {
            .call => |c| c,
            .juxtaposition => |jx| self.fusedCall(jx),
            else => null,
        };
    }

    /// The head call an unsettled `expr { … }` fuses its block onto, as
    /// `settle` reads the group. Null when the head names a type the group
    /// constructs.
    fn fusedCall(self: ErrorAnalysis, jx: ast.Juxtaposition) ?ast.Call {
        if (jx.expr.data != .call) return null;
        const head = jx.expr.data.call;
        if (lower_juxtaposition.constructs(self.l, jx.expr) or self.namesBodyTypeConstructor(head.callee)) return null;
        return head;
    }

    /// Whether `callee` names a generic struct or a generic `-> Type` function
    /// that the body declares before the site. Lowering registers one only
    /// once its statement lowers, so `constructs` does not see it here.
    fn namesBodyTypeConstructor(self: ErrorAnalysis, callee: *const Node) bool {
        if (callee.data != .identifier) return false;
        var scope = self.locals;
        while (scope) |current| : (scope = current.parent) {
            var i = current.preceding.len;
            while (i > 0) {
                i -= 1;
                const stmt = current.preceding[i];
                if (!std.mem.eql(u8, stmt.data.declName() orelse continue, callee.data.identifier.name)) continue;
                const decl = if (stmt.data == .const_decl) stmt.data.const_decl.value else stmt;
                return switch (decl.data) {
                    .struct_decl => |sd| sd.type_params.len > 0,
                    .fn_decl => |*fd| fd.type_params.len > 0 and lower_decl.fnReturnsTypeValue(fd),
                    else => false,
                };
            }
        }
        return false;
    }

    /// Visit the callee of every call `node` hands back with no `return`
    /// keyword, into a result of type `target`. A `while` or `for` body is not
    /// that position.
    fn eachTailCallee(self: ErrorAnalysis, node: *const Node, target: ?TypeId, enclosing_fd: ?*const ast.FnDecl, visitor: anytype) void {
        switch (node.data) {
            .block => |b| {
                if (!b.produces_value or b.stmts.len == 0) return;
                const scope = LocalScope{ .preceding = b.stmts[0 .. b.stmts.len - 1], .parent = self.locals };
                var nested = self;
                nested.locals = &scope;
                nested.eachTailCallee(b.stmts[b.stmts.len - 1], target, enclosing_fd, visitor);
            },
            .if_expr => |ie| {
                const scope = payloadScope(ie.binding_name, ie.condition, self.locals);
                var nested = self;
                nested.locals = &scope;
                nested.eachTailCallee(ie.then_branch, target, enclosing_fd, visitor);
                if (ie.else_branch) |eb| self.eachTailCallee(eb, target, enclosing_fd, visitor);
            },
            .match_expr => |me| for (me.arms) |arm| {
                const scope = armScope(arm, me.subject, self.locals);
                var nested = self;
                nested.locals = &scope;
                nested.eachTailCallee(arm.body, target, enclosing_fd, visitor);
            },
            .call => |c| visitor.visit(self, c, target, enclosing_fd),
            .juxtaposition => |jx| if (self.fusedCall(jx)) |c| visitor.visit(self, c, target, enclosing_fd),
            // The env scope's value is its body's.
            .jni_env_block => |eb| self.eachTailCallee(eb.body, target, enclosing_fd, visitor),
            // Every other form hands back no call's failure: a `try`, a
            // `catch` and a `??` route it where they are collected.
            .root,
            .fn_decl,
            .int_literal,
            .float_literal,
            .bool_literal,
            .string_literal,
            .char_literal,
            .identifier,
            .enum_literal,
            .binary_op,
            .chained_comparison,
            .unary_op,
            .field_access,
            .match_arm,
            .const_decl,
            .var_decl,
            .assignment,
            .multi_assign,
            .destructure_decl,
            .enum_decl,
            .struct_decl,
            .struct_literal,
            .union_decl,
            .error_set_decl,
            .lambda,
            .type_expr,
            .param,
            .defer_stmt,
            .push_stmt,
            .comptime_expr,
            .error_directive,
            .insert_expr,
            .return_expr,
            .import_decl,
            .namespace_decl,
            .scope_decl,
            .spread_decl,
            .array_type_expr,
            .slice_type_expr,
            .array_literal,
            .parameterized_type_expr,
            .index_expr,
            .slice_expr,
            .pointer_type_expr,
            .many_pointer_type_expr,
            .optional_type_expr,
            .error_type_expr,
            .raise_expr,
            .try_expr,
            .catch_expr,
            .caller_site,
            .pack_index_type_expr,
            .comptime_pack_ref,
            .force_unwrap,
            .null_coalesce,
            .deref_expr,
            .postfix_cast,
            .null_literal,
            .while_expr,
            .for_expr,
            .spread_expr,
            .named_arg,
            .trailing_block,
            .self_block,
            .break_expr,
            .continue_expr,
            .undef_literal,
            .default_value,
            .inferred_type,
            .intrinsic_expr,
            .library_decl,
            .framework_decl,
            .function_type_expr,
            .closure_type_expr,
            .tuple_type_expr,
            .return_type_expr,
            .tuple_literal,
            .ufcs_alias,
            .c_import_decl,
            .protocol_decl,
            .open_set_decl,
            .impl_block,
            .ffi_intrinsic_call,
            .runtime_class_decl,
            .asm_expr,
            .asm_global,
            .context_extend_decl,
            => {},
        }
    }

    /// The call a failable body hands back with no `return` keyword, into a
    /// result of type `target`.
    fn contributeTailCall(self: ErrorAnalysis, node: *const Node, target: ?TypeId, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool, enclosing_fd: ?*const ast.FnDecl) void {
        var visitor = struct {
            tags: *std.ArrayList(u32),
            edges: *std.ArrayList(*const ast.FnDecl),
            dyn: *bool,
            fn visit(v: *@This(), analysis: ErrorAnalysis, call: ast.Call, site_target: ?TypeId, fd: ?*const ast.FnDecl) void {
                analysis.contributeCallee(call, site_target, fd, v.tags, v.edges, v.dyn);
            }
        }{ .tags = tags, .edges = edges, .dyn = dyn };
        self.eachTailCallee(node, target, enclosing_fd, &visitor);
    }

    /// Does this `??` operand hand back a failure rather than an optional?
    /// The collect-time reading of `operandIsFailableLike`: this pass runs
    /// before body lowering, so no local carries a type yet.
    fn operandFails(self: ErrorAnalysis, node: *const Node, enclosing_fd: ?*const ast.FnDecl) bool {
        switch (node.data) {
            .null_coalesce => |inner| return self.operandFails(inner.lhs, enclosing_fd) and self.operandFails(inner.rhs, enclosing_fd),
            // A checked assertion is failable by shape; `.(?T)` is the soft
            // form, a plain optional value.
            .postfix_cast => |pc| return pc.type_expr.data != .optional_type_expr,
            // Every other form fails when a call it hands back does.
            .root,
            .fn_decl,
            .block,
            .int_literal,
            .float_literal,
            .bool_literal,
            .string_literal,
            .char_literal,
            .identifier,
            .enum_literal,
            .binary_op,
            .chained_comparison,
            .unary_op,
            .call,
            .field_access,
            .if_expr,
            .match_expr,
            .match_arm,
            .const_decl,
            .var_decl,
            .assignment,
            .multi_assign,
            .destructure_decl,
            .enum_decl,
            .struct_decl,
            .struct_literal,
            .union_decl,
            .error_set_decl,
            .lambda,
            .type_expr,
            .param,
            .defer_stmt,
            .push_stmt,
            .comptime_expr,
            .error_directive,
            .insert_expr,
            .return_expr,
            .import_decl,
            .namespace_decl,
            .scope_decl,
            .spread_decl,
            .array_type_expr,
            .slice_type_expr,
            .array_literal,
            .parameterized_type_expr,
            .index_expr,
            .slice_expr,
            .pointer_type_expr,
            .many_pointer_type_expr,
            .optional_type_expr,
            .error_type_expr,
            .raise_expr,
            .try_expr,
            .catch_expr,
            .caller_site,
            .pack_index_type_expr,
            .comptime_pack_ref,
            .force_unwrap,
            .deref_expr,
            .null_literal,
            .while_expr,
            .for_expr,
            .spread_expr,
            .named_arg,
            .trailing_block,
            .juxtaposition,
            .self_block,
            .break_expr,
            .continue_expr,
            .undef_literal,
            .default_value,
            .inferred_type,
            .intrinsic_expr,
            .library_decl,
            .framework_decl,
            .function_type_expr,
            .closure_type_expr,
            .tuple_type_expr,
            .return_type_expr,
            .tuple_literal,
            .ufcs_alias,
            .c_import_decl,
            .protocol_decl,
            .open_set_decl,
            .impl_block,
            .ffi_intrinsic_call,
            .runtime_class_decl,
            .jni_env_block,
            .asm_expr,
            .asm_global,
            .context_extend_decl,
            => {},
        }
        var visitor = struct {
            fails: bool,
            fn visit(v: *@This(), analysis: ErrorAnalysis, call: ast.Call, _: ?TypeId, fd: ?*const ast.FnDecl) void {
                if (analysis.calleeIsFailable(call.callee, fd)) v.fails = true;
            }
        }{ .fails = false };
        self.eachTailCallee(node, null, enclosing_fd, &visitor);
        return visitor.fails;
    }

    /// Does a call through this callee spelling carry an error channel? Read
    /// from what the source WROTE — a lambda's return, any callee
    /// declaration's return, a callable binding's return. A spelling collect
    /// cannot read fails: the extra contribution then routes it through
    /// `contributeCallee`, which marks it `dyn`.
    fn calleeIsFailable(self: ErrorAnalysis, callee: *const Node, enclosing_fd: ?*const ast.FnDecl) bool {
        if (callee.data == .lambda)
            return Lowering.astChannelNode(callee.data.lambda.return_type) != null;
        if (self.calleeSelection(callee, null, enclosing_fd)) |selection| switch (selection) {
            .callees => |callees| {
                if (callees.unnarrowed) |ufcs| if (Lowering.astChannelNode(ufcs.return_type) != null) return true;
                return Lowering.astChannelNode(callees.decl.return_type) != null;
            },
            .variant => return false,
        };
        if (callee.data == .identifier) {
            if (self.slotReturn(enclosing_fd, callee.data.identifier.name)) |ret| return self.l.errorChannelOf(ret) != null;
        }
        return true;
    }

    /// The return of the callable binding `name` selects at the site, or null
    /// when `name` selects none.
    fn slotReturn(self: ErrorAnalysis, fd: ?*const ast.FnDecl, name: []const u8) ?TypeId {
        return self.l.slotReturnType(self.bindingType(fd, name) orelse return null);
    }

    /// The declaration `"<head>.<method>"` names, else null.
    fn qualifiedDecl(self: ErrorAnalysis, head: []const u8, method: []const u8) ?*const ast.FnDecl {
        const qualified = std.fmt.allocPrint(self.l.alloc, "{s}.{s}", .{ head, method }) catch return null;
        defer self.l.alloc.free(qualified);
        return switch (self.l.qualifiedMemberVerdict(qualified)) {
            .selected => |selected| self.l.selectedFunction(selected),
            .missing, .ambiguous => null,
            .not_qualified => self.l.edgeCalleeDecl(qualified, self.l.current_source_file),
        };
    }

    /// The method a call on a `ty` receiver dispatches to. `ty`'s own
    /// declaration answers first — a plain struct through its author, a
    /// generic instance through its stamped one: two modules may each declare
    /// a `Name`, so the `Name.method` spelling speaks only for a type with no
    /// known author.
    fn receiverMethod(self: ErrorAnalysis, ty: TypeId, method: []const u8) ?*const ast.FnDecl {
        if (self.l.plainStructMethod(ty, method)) |m| return m.fd;
        if (self.nominalName(ty)) |name| {
            if (self.l.genericInstanceMethod(name, method)) |gm| return gm.fd;
            if (!self.l.methodSetIsKnown(ty)) {
                if (self.qualifiedDecl(name, method)) |fd| return fd;
            }
        }
        return self.ufcsDecl(method);
    }

    /// The declarations a dot-call on a `ty` receiver may reach. Narrowing is
    /// not known here, so on an optional these are both the payload's method
    /// and a free function that takes the optional.
    fn receiverCallees(self: ErrorAnalysis, ty: TypeId, method: []const u8) ?Callees {
        const payload = self.optionalPayload(ty) orelse return Callees.of(self.receiverMethod(ty, method));
        const narrowed = self.receiverCallees(payload, method) orelse return null;
        const ufcs = self.ufcsDecl(method) orelse return narrowed;
        if (narrowed.decl == ufcs or !self.takesOptional(ufcs)) return narrowed;
        return .{ .decl = narrowed.decl, .unnarrowed = ufcs };
    }

    /// Whether a dot-call on an un-narrowed optional reaches the free function
    /// `fd`. A receiver parameter that mentions a binder takes the optional
    /// when, past its pointer layers, it is a bare binder or an optional; any
    /// other takes it when it resolves to an optional or `any`.
    fn takesOptional(self: ErrorAnalysis, fd: *const ast.FnDecl) bool {
        if (fd.params.len == 0) return false;
        const receiver = fd.params[0].type_expr;
        for (fd.type_params) |tp| {
            if (!Lowering.matchTypeParamStatic(receiver, tp.name)) continue;
            var core = receiver;
            while (core.data == .pointer_type_expr) core = core.data.pointer_type_expr.pointee_type;
            return core.data == .optional_type_expr or !Lowering.ufcsReceiverConcrete(fd);
        }
        const ty = self.derefed(self.l.resolveTypeInEnvironment(self.l.functionEnvironment(fd), receiver));
        return ty == .unresolved or ty == .any or self.optionalPayload(ty) != null;
    }

    /// The free function a dot-call selects. Dot-dispatch onto a free function
    /// is opt-in — a `ufcs` alias or a fn declared `name :: ufcs (...)` — so a
    /// plain free function of the same bare name selects nothing.
    fn ufcsDecl(self: ErrorAnalysis, method: []const u8) ?*const ast.FnDecl {
        const alias = self.l.ufcsAliasTarget(method);
        const fd = self.l.edgeCalleeDecl(alias orelse method, self.l.current_source_file) orelse return null;
        return if (alias != null or fd.is_ufcs) fd else null;
    }

    fn nominalName(self: ErrorAnalysis, original: TypeId) ?[]const u8 {
        const ty = self.derefed(original);
        if (ty.isBuiltin()) return null;
        return switch (self.l.module.types.get(ty)) {
            .@"struct" => |s| self.l.module.types.getString(s.name),
            else => null,
        };
    }

    fn bindingType(self: ErrorAnalysis, fd: ?*const ast.FnDecl, name: []const u8) ?TypeId {
        return switch (self.nameBinding(fd, name) orelse return null) {
            .typed => |ty| ty,
            .value => |v| value: {
                var initializer = self;
                initializer.locals = &v.scope;
                break :value initializer.receiverType(fd, v.node);
            },
            // A failure's channel is read through its attempt.
            .failure => .unresolved,
        };
    }

    /// The result slot holding the error of `value` when `value` attempts a
    /// failable — a call whose callee is written with a channel — else null.
    fn errorSlot(self: ErrorAnalysis, fd: ?*const ast.FnDecl, value: *const Node, ty: TypeId) ?usize {
        if (value.data != .call or !self.calleeIsFailable(value.data.call.callee, fd) or ty.isBuiltin()) return null;
        return switch (self.l.module.types.get(ty)) {
            .failable => |f| self.l.module.types.failableValueSlotCount(f),
            .@"error" => 0,
            else => null,
        };
    }

    // A local initializer sees only preceding declarations, including when
    // it shadows a receiver in an outer scope.
    fn nameBinding(self: ErrorAnalysis, fd: ?*const ast.FnDecl, name: []const u8) ?Binding {
        var scope = self.locals;
        while (scope) |current| : (scope = current.parent) {
            var i = current.preceding.len;
            while (i > 0) {
                i -= 1;
                const node = current.preceding[i];
                var preceding = current.*;
                preceding.preceding = current.preceding[0..i];
                if (node.data == .destructure_decl) {
                    const d = node.data.destructure_decl;
                    var initializer = self;
                    initializer.locals = &preceding;
                    for (d.names, 0..) |target, index| {
                        if (!std.mem.eql(u8, target, name)) continue;
                        const ty = initializer.receiverType(fd, d.value);
                        if (initializer.errorSlot(fd, d.value, ty) == index) return .{ .failure = .{ .node = d.value, .scope = preceding } };
                        const len = self.l.module.types.productLen(ty) orelse return .{ .typed = .unresolved };
                        return .{ .typed = if (index < len) self.l.module.types.productFieldType(ty, index) else .unresolved };
                    }
                    continue;
                }
                const binding: struct { name: []const u8, annotation: ?*Node, value: ?*Node } = switch (node.data) {
                    .var_decl => |v| .{ .name = v.name, .annotation = v.type_annotation, .value = v.value },
                    .const_decl => |c| .{ .name = c.name, .annotation = c.type_annotation, .value = @as(?*Node, c.value) },
                    else => continue,
                };
                if (!std.mem.eql(u8, binding.name, name)) continue;
                if (binding.annotation) |annotation| return .{ .typed = self.l.resolveType(annotation) };
                const value = binding.value orelse return .{ .typed = .unresolved };
                return .{ .value = .{ .node = value, .scope = preceding } };
            }
            if (current.payload) |payload| {
                if (std.mem.eql(u8, payload.name, name)) {
                    var outer = self;
                    outer.locals = current.parent;
                    const ty = outer.receiverType(fd, payload.condition);
                    return .{ .typed = self.optionalPayload(ty) orelse ty };
                }
            }
            if (current.arm) |arm| {
                if (std.mem.eql(u8, arm.capture, name)) {
                    var outer = self;
                    outer.locals = current.parent;
                    return .{ .typed = self.l.matchCaptureType(outer.receiverType(fd, arm.subject), arm.pattern) orelse .unresolved };
                }
            }
            if (current.caught) |caught| {
                if (std.mem.eql(u8, caught.name, name)) return .{ .failure = .{ .node = caught.attempted, .scope = .{ .parent = current.parent } } };
            }
            if (current.lambda) |lambda| {
                for (lambda.params) |p| {
                    if (std.mem.eql(u8, p.name, name)) return .{ .typed = self.l.resolveType(p.type_expr) };
                }
                // An env field's value reads the enclosing body, whose bindings this scope does not see.
                for (lambda.env) |field| {
                    if (std.mem.eql(u8, field.name, name)) return .{ .typed = .unresolved };
                }
            }
            if (current.loop) |loop| {
                for (loop.captures, 0..) |capture, index| {
                    if (!std.mem.eql(u8, capture.name, name)) continue;
                    const iterable = loop.iterables[index];
                    var outer = self;
                    outer.locals = current.parent;
                    const element = if (capture.type_annotation) |annotation|
                        self.l.resolveType(annotation)
                    else if (iterable.is_range)
                        TypeId.i64
                    else
                        outer.iterableElementType(fd, iterable.expr);
                    return .{ .typed = if (capture.by_ref) self.l.module.types.ptrTo(element) else element };
                }
            }
        }
        if (fd) |decl| for (decl.params) |p| {
            if (std.mem.eql(u8, p.name, name)) return .{ .typed = self.l.resolveType(p.type_expr) };
        };
        // Past these scopes a name reads as lowering reads it: a live lowering scope's binding, else a module-level value.
        const read = Node{ .span = .{ .start = 0, .end = 0 }, .data = .{ .identifier = .{ .name = name } } };
        return switch (self.l.inferExprType(&read)) {
            .unresolved, .type_value => null,
            else => |ty| .{ .typed = ty },
        };
    }

    fn armScope(arm: ast.MatchArm, subject: *const Node, parent: ?*const LocalScope) LocalScope {
        return .{ .parent = parent, .arm = if (arm.capture) |c| .{ .capture = c, .pattern = arm.pattern, .subject = subject } else null };
    }

    fn payloadScope(name: ?[]const u8, condition: *const Node, parent: ?*const LocalScope) LocalScope {
        return .{ .parent = parent, .payload = if (name) |n| .{ .name = n, .condition = condition } else null };
    }

    fn iterableElementType(self: ErrorAnalysis, fd: ?*const ast.FnDecl, expr: *const Node) TypeId {
        // An optional is iterated only where narrowing proves it present.
        const source = self.receiverType(fd, expr);
        const ty = self.derefed(self.optionalPayload(source) orelse source);
        if (!ty.isBuiltin() and self.l.module.types.get(ty) == .@"struct") {
            const fields = self.l.module.types.get(ty).@"struct".fields;
            for (fields) |field| {
                if (!std.mem.eql(u8, self.l.module.types.getString(field.name), "items")) continue;
                if (self.l.module.types.sliceInfoOf(field.ty)) |slice| return slice.element;
                if (!field.ty.isBuiltin() and self.l.module.types.get(field.ty) == .many_pointer) {
                    for (fields) |other| {
                        if (std.mem.eql(u8, self.l.module.types.getString(other.name), "len"))
                            return self.l.module.types.get(field.ty).many_pointer.element;
                    }
                }
            }
        }
        return self.l.getElementType(ty);
    }

    fn optionalPayload(self: ErrorAnalysis, ty: TypeId) ?TypeId {
        if (ty.isBuiltin()) return null;
        const info = self.l.module.types.get(ty);
        return if (info == .optional) info.optional.child else null;
    }

    fn derefed(self: ErrorAnalysis, ty: TypeId) TypeId {
        if (ty.isBuiltin()) return ty;
        const info = self.l.module.types.get(ty);
        return if (info == .pointer) info.pointer.pointee else ty;
    }

    fn receiverType(self: ErrorAnalysis, fd: ?*const ast.FnDecl, node: *const Node) TypeId {
        switch (node.data) {
            .identifier => |id| if (self.bindingType(fd, id.name)) |ty| return ty,
            .unary_op => |op| if (op.op == .address_of)
                return self.l.module.types.ptrTo(self.receiverType(fd, op.operand)),
            .field_access => |fa| {
                const object = self.receiverType(fd, fa.object);
                // A plain field of an optional is read only where narrowing proves it present.
                const owner = if (fa.is_optional) object else self.optionalPayload(object) orelse object;
                if (self.l.exprTyper().memberType(owner, fa.field, fa.is_optional)) |ty| return ty;
            },
            .index_expr => |ix| {
                if (self.l.exprTyper().indexType(self.receiverType(fd, ix.object))) |ty| return ty;
            },
            .slice_expr => |sl| {
                if (self.l.exprTyper().sliceType(self.receiverType(fd, sl.object), sl.end == null)) |ty| return ty;
            },
            .force_unwrap => |fu| if (self.optionalPayload(self.receiverType(fd, fu.operand))) |payload| return payload,
            .call => |call| result: {
                if (call.callee.data != .field_access) break :result;
                const receiver = call.callee.data.field_access.object;
                if (receiver.data != .identifier) break :result;
                const ty = self.bindingType(fd, receiver.data.identifier.name) orelse break :result;
                const callees = self.receiverCallees(ty, call.callee.data.field_access.field) orelse break :result;
                const ret = self.declaredReturn(callees.decl) orelse break :result;
                const ufcs = callees.unnarrowed orelse return ret;
                if ((self.declaredReturn(ufcs) orelse break :result) != ret) break :result;
                return ret;
            },
            .try_expr => |attempt| {
                if (attempt.operand.data == .block) return self.receiverType(fd, attempt.operand);
                return self.successType(fd, attempt.operand);
            },
            .catch_expr => |handler| {
                const attempted = Lowering.catchAttempted(&handler);
                return if (attempted.boundary) self.receiverType(fd, attempted.node) else self.successType(fd, attempted.node);
            },
            .block => |block| {
                if (!block.produces_value or block.stmts.len == 0) return .void;
                const scope = LocalScope{ .preceding = block.stmts[0 .. block.stmts.len - 1], .parent = self.locals };
                var nested = self;
                nested.locals = &scope;
                return nested.receiverType(fd, block.stmts[block.stmts.len - 1]);
            },
            else => {},
        }
        return self.l.inferExprType(node);
    }

    fn declaredReturn(self: ErrorAnalysis, fd: *const ast.FnDecl) ?TypeId {
        if (fd.type_params.len != 0) return null;
        return self.l.resolveTypeInEnvironment(self.l.functionEnvironment(fd), self.l.writtenReturn(fd) orelse return null);
    }

    fn successType(self: ErrorAnalysis, fd: ?*const ast.FnDecl, operand: *const Node) TypeId {
        const ty = self.receiverType(fd, operand);
        const channel = self.l.errorChannelOf(ty) orelse return .unresolved;
        return if (ty == channel) .void else self.l.failableSuccessType(ty);
    }

    /// Collect the error TAGS raised + the call EDGES of a function body, for
    /// the inferred-set fix-point. Stops at nested function boundaries.
    pub fn collectErrorSites(self: ErrorAnalysis, node: *const Node, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool, enclosing_fd: ?*const ast.FnDecl) void {
        if (self.read == null) {
            var read: std.AutoHashMapUnmanaged(*const Node, void) = .empty;
            defer read.deinit(self.l.alloc);
            var collect = self;
            collect.read = &read;
            return collect.collectErrorSites(node, tags, edges, dyn, enclosing_fd);
        }
        switch (node.data) {
            .raise_expr => |rs| {
                if (self.l.raisedMember(rs.tag)) |rm| {
                    if (rm.set) |set| {
                        // What a qualified member contributes is its STATIC TYPE —
                        // the whole set, not the one member named at the site.
                        self.contributeSet(set, tags);
                    } else {
                        tags.append(self.l.alloc, self.l.anonymousErrorMember(rm.member)) catch {};
                    }
                } else self.contributeRaisedValue(rs.tag, tags, edges, dyn, enclosing_fd);
                self.collectErrorSites(rs.tag, tags, edges, dyn, enclosing_fd);
            },
            .try_expr => |te| {
                if (self.madeCall(te.operand)) |call| {
                    self.contributeCallee(call, null, enclosing_fd, tags, edges, dyn);
                } else if (te.operand.data != .block) {
                    // A `try` on a non-call — a closure / fn-pointer value, a
                    // checked assertion (`av.(T)`) — escapes through a channel
                    // no declaration names. A `try { … }` boundary escapes
                    // through the sites the recursion below collects.
                    dyn.* = true;
                }
                self.collectErrorSites(te.operand, tags, edges, dyn, enclosing_fd);
            },
            .block => |b| {
                for (b.stmts, 0..) |stmt, i| {
                    const scope = LocalScope{ .preceding = b.stmts[0..i], .parent = self.locals };
                    var nested = self;
                    nested.locals = &scope;
                    nested.collectErrorSites(stmt, tags, edges, dyn, enclosing_fd);
                }
            },
            .if_expr => |ie| {
                self.collectErrorSites(ie.condition, tags, edges, dyn, enclosing_fd);
                const scope = payloadScope(ie.binding_name, ie.condition, self.locals);
                var nested = self;
                nested.locals = &scope;
                nested.collectErrorSites(ie.then_branch, tags, edges, dyn, enclosing_fd);
                if (ie.else_branch) |eb| self.collectErrorSites(eb, tags, edges, dyn, enclosing_fd);
            },
            .match_expr => |me| {
                self.collectErrorSites(me.subject, tags, edges, dyn, enclosing_fd);
                for (me.arms) |arm| {
                    const scope = armScope(arm, me.subject, self.locals);
                    var nested = self;
                    nested.locals = &scope;
                    nested.collectErrorSites(arm.body, tags, edges, dyn, enclosing_fd);
                }
            },
            .while_expr => |w| {
                self.collectErrorSites(w.condition, tags, edges, dyn, enclosing_fd);
                const scope = payloadScope(w.binding_name, w.condition, self.locals);
                var nested = self;
                nested.locals = &scope;
                nested.collectErrorSites(w.body, tags, edges, dyn, enclosing_fd);
            },
            .for_expr => |f| {
                for (f.iterables) |it| {
                    self.collectErrorSites(it.expr, tags, edges, dyn, enclosing_fd);
                    if (it.range_end) |re| self.collectErrorSites(re, tags, edges, dyn, enclosing_fd);
                }
                const scope = LocalScope{ .loop = &f, .parent = self.locals };
                var nested = self;
                nested.locals = &scope;
                nested.collectErrorSites(f.body, tags, edges, dyn, enclosing_fd);
            },
            .return_expr => |r| if (r.value) |v| {
                // `return callee(...)` FORWARDS the callee's error channel, so
                // it contributes the callee's set exactly like a `try` edge.
                if (v.data == .call or v.data == .juxtaposition) {
                    const target = self.resultType(enclosing_fd);
                    if (self.madeCall(v)) |call| self.contributeCallee(call, target, enclosing_fd, tags, edges, dyn);
                }
                self.collectErrorSites(v, tags, edges, dyn, enclosing_fd);
            },
            .var_decl => |v| if (v.value) |val| self.collectErrorSites(val, tags, edges, dyn, enclosing_fd),
            .const_decl => |c| self.collectErrorSites(c.value, tags, edges, dyn, enclosing_fd),
            .destructure_decl => |d| self.collectErrorSites(d.value, tags, edges, dyn, enclosing_fd),
            .assignment => |a| {
                self.collectErrorSites(a.target, tags, edges, dyn, enclosing_fd);
                self.collectErrorSites(a.value, tags, edges, dyn, enclosing_fd);
            },
            .multi_assign => |m| {
                for (m.targets) |t| self.collectErrorSites(t, tags, edges, dyn, enclosing_fd);
                for (m.values) |v| self.collectErrorSites(v, tags, edges, dyn, enclosing_fd);
            },
            .call => |c| {
                self.collectErrorSites(c.callee, tags, edges, dyn, enclosing_fd);
                for (c.args) |a| self.collectErrorSites(a, tags, edges, dyn, enclosing_fd);
            },
            .binary_op => |b| {
                self.collectErrorSites(b.lhs, tags, edges, dyn, enclosing_fd);
                self.collectErrorSites(b.rhs, tags, edges, dyn, enclosing_fd);
            },
            .unary_op => |u| self.collectErrorSites(u.operand, tags, edges, dyn, enclosing_fd),
            .deref_expr => |d| self.collectErrorSites(d.operand, tags, edges, dyn, enclosing_fd),
            .force_unwrap => |fu| self.collectErrorSites(fu.operand, tags, edges, dyn, enclosing_fd),
            .null_coalesce => |nc| self.collectCoalesce(&nc, tags, edges, dyn, enclosing_fd, false),
            .field_access => |fa| self.collectErrorSites(fa.object, tags, edges, dyn, enclosing_fd),
            .index_expr => |ix| {
                self.collectErrorSites(ix.object, tags, edges, dyn, enclosing_fd);
                self.collectErrorSites(ix.index, tags, edges, dyn, enclosing_fd);
            },
            .spread_expr => |s| self.collectErrorSites(s.operand, tags, edges, dyn, enclosing_fd),
            // The handler body's own escapes forward; what the fallback
            // attempts is absorbed.
            .catch_expr => |ce| {
                self.collectAbsorbed(ce.operand, tags, edges, dyn, enclosing_fd);
                const scope = LocalScope{ .caught = if (ce.binding) |b| .{ .name = b, .attempted = ce.operand } else null, .parent = self.locals };
                var nested = self;
                nested.locals = &scope;
                nested.collectErrorSites(ce.body, tags, edges, dyn, enclosing_fd);
            },
            .defer_stmt => |d| self.collectErrorSites(d.expr, tags, edges, dyn, enclosing_fd),
            .push_stmt => |p| {
                self.collectErrorSites(p.context_expr, tags, edges, dyn, enclosing_fd);
                self.collectErrorSites(p.body, tags, edges, dyn, enclosing_fd);
            },
            .array_literal => |al| for (al.elements) |el| self.collectErrorSites(el, tags, edges, dyn, enclosing_fd),
            .tuple_literal => |tl| for (tl.elements) |el| self.collectErrorSites(el.value, tags, edges, dyn, enclosing_fd),
            .chained_comparison => |cc| for (cc.operands) |o| self.collectErrorSites(o, tags, edges, dyn, enclosing_fd),
            .slice_expr => |se| {
                self.collectErrorSites(se.object, tags, edges, dyn, enclosing_fd);
                if (se.start) |s| self.collectErrorSites(s, tags, edges, dyn, enclosing_fd);
                if (se.end) |e| self.collectErrorSites(e, tags, edges, dyn, enclosing_fd);
            },
            .postfix_cast => |pc| self.collectErrorSites(pc.operand, tags, edges, dyn, enclosing_fd),
            .named_arg => |na| self.collectErrorSites(na.value, tags, edges, dyn, enclosing_fd),
            .struct_literal => |sl| {
                for (sl.field_inits) |fi| self.collectErrorSites(fi.value, tags, edges, dyn, enclosing_fd);
                if (sl.init_block) |ib| self.collectErrorSites(ib, tags, edges, dyn, enclosing_fd);
            },
            // Unsettled: read as `settle` will. A construction's items are
            // field values; a call's brace group is its trailing closure's
            // body, which escapes through the closure.
            .juxtaposition => |jx| {
                self.collectErrorSites(jx.expr, tags, edges, dyn, enclosing_fd);
                for (jx.env) |field| self.collectErrorSites(field.value, tags, edges, dyn, enclosing_fd);
                if (self.fusedCall(jx) == null) {
                    for (jx.block.data.block.stmts) |item| self.collectErrorSites(item, tags, edges, dyn, enclosing_fd);
                    if (jx.init_block) |ib| self.collectErrorSites(ib, tags, edges, dyn, enclosing_fd);
                }
            },
            .self_block => |sb| {
                self.collectErrorSites(sb.operand, tags, edges, dyn, enclosing_fd);
                self.collectErrorSites(sb.block, tags, edges, dyn, enclosing_fd);
            },
            .ffi_intrinsic_call => |fc| for (fc.args) |a| self.collectErrorSites(a, tags, edges, dyn, enclosing_fd),
            .jni_env_block => |eb| {
                self.collectErrorSites(eb.env, tags, edges, dyn, enclosing_fd);
                self.collectErrorSites(eb.body, tags, edges, dyn, enclosing_fd);
            },
            .asm_expr => |ae| for (ae.operands) |op| self.collectErrorSites(op.payload, tags, edges, dyn, enclosing_fd),
            // A nested function's body escapes through its own channel; a
            // closure's env values are formed here.
            .fn_decl => {},
            .lambda => |lam| for (lam.env) |field| self.collectErrorSites(field.value, tags, edges, dyn, enclosing_fd),
            .trailing_block => |tb| self.collectErrorSites(tb.lambda, tags, edges, dyn, enclosing_fd),
            // A compile-time evaluation's failure halts the build.
            .comptime_expr, .insert_expr => {},
            .root,
            .match_arm,
            .param,
            .enum_decl,
            .struct_decl,
            .union_decl,
            .error_set_decl,
            .error_directive,
            .import_decl,
            .namespace_decl,
            .scope_decl,
            .spread_decl,
            .library_decl,
            .framework_decl,
            .ufcs_alias,
            .c_import_decl,
            .protocol_decl,
            .open_set_decl,
            .impl_block,
            .runtime_class_decl,
            .asm_global,
            .context_extend_decl,
            .type_expr,
            .array_type_expr,
            .slice_type_expr,
            .parameterized_type_expr,
            .pointer_type_expr,
            .many_pointer_type_expr,
            .optional_type_expr,
            .error_type_expr,
            .pack_index_type_expr,
            .function_type_expr,
            .closure_type_expr,
            .tuple_type_expr,
            .return_type_expr,
            .inferred_type,
            .int_literal,
            .float_literal,
            .bool_literal,
            .string_literal,
            .char_literal,
            .identifier,
            .enum_literal,
            .null_literal,
            .undef_literal,
            .default_value,
            .caller_site,
            .comptime_pack_ref,
            .intrinsic_expr,
            .break_expr,
            .continue_expr,
            => {},
        }
    }

    /// A `??` chain routes each operand's failure to the operand that follows,
    /// so every operand but the last is absorbed. The last one propagates,
    /// unless `absorbed` — a `catch` over the chain takes its total failure.
    fn collectCoalesce(self: ErrorAnalysis, nc: *const ast.NullCoalesce, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool, enclosing_fd: ?*const ast.FnDecl, absorbed: bool) void {
        self.collectLink(nc.lhs, tags, edges, dyn, enclosing_fd);
        // `??` is right-associative, so the chain continues down the rhs.
        if (nc.rhs.data == .null_coalesce) {
            self.collectCoalesce(&nc.rhs.data.null_coalesce, tags, edges, dyn, enclosing_fd, absorbed);
            return;
        }
        if (absorbed) {
            self.collectLink(nc.rhs, tags, edges, dyn, enclosing_fd);
            return;
        }
        self.collectErrorSites(nc.rhs, tags, edges, dyn, enclosing_fd);
        // The last operand of a chain that routes failure is a tail: its calls
        // escape. An optional `??` routes no failure, and a value terminator
        // (a `try` among them, collected above) ends the chain, so neither
        // adds one.
        if (self.operandFails(nc.lhs, enclosing_fd) and self.operandFails(nc.rhs, enclosing_fd))
            self.contributeTailCall(nc.rhs, self.successType(enclosing_fd, nc.lhs), tags, edges, dyn, enclosing_fd);
    }

    /// A `??` operand whose failure the chain routes onward. A `try` is a
    /// value, not a link, so its failure escapes.
    fn collectLink(self: ErrorAnalysis, node: *const Node, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool, enclosing_fd: ?*const ast.FnDecl) void {
        if (node.data == .try_expr)
            self.collectErrorSites(node, tags, edges, dyn, enclosing_fd)
        else
            self.collectAbsorbed(node, tags, edges, dyn, enclosing_fd);
    }

    /// An operand whose failure a fallback absorbs: its own attempt goes
    /// nowhere, while a `try` nested inside it re-raises before the fallback
    /// runs and still escapes. A `try { … }` boundary owns every escape
    /// inside it.
    fn collectAbsorbed(self: ErrorAnalysis, node: *const Node, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool, enclosing_fd: ?*const ast.FnDecl) void {
        switch (node.data) {
            .null_coalesce => |nc| self.collectCoalesce(&nc, tags, edges, dyn, enclosing_fd, true),
            .try_expr => |te| if (te.operand.data != .block) self.collectAbsorbed(te.operand, tags, edges, dyn, enclosing_fd),
            // Every other form's own attempt is absorbed, and what it holds
            // escapes.
            .root,
            .fn_decl,
            .block,
            .int_literal,
            .float_literal,
            .bool_literal,
            .string_literal,
            .char_literal,
            .identifier,
            .enum_literal,
            .binary_op,
            .chained_comparison,
            .unary_op,
            .call,
            .field_access,
            .if_expr,
            .match_expr,
            .match_arm,
            .const_decl,
            .var_decl,
            .assignment,
            .multi_assign,
            .destructure_decl,
            .enum_decl,
            .struct_decl,
            .struct_literal,
            .union_decl,
            .error_set_decl,
            .lambda,
            .type_expr,
            .param,
            .defer_stmt,
            .push_stmt,
            .comptime_expr,
            .error_directive,
            .insert_expr,
            .return_expr,
            .import_decl,
            .namespace_decl,
            .scope_decl,
            .spread_decl,
            .array_type_expr,
            .slice_type_expr,
            .array_literal,
            .parameterized_type_expr,
            .index_expr,
            .slice_expr,
            .pointer_type_expr,
            .many_pointer_type_expr,
            .optional_type_expr,
            .error_type_expr,
            .raise_expr,
            .catch_expr,
            .caller_site,
            .pack_index_type_expr,
            .comptime_pack_ref,
            .force_unwrap,
            .deref_expr,
            .postfix_cast,
            .null_literal,
            .while_expr,
            .for_expr,
            .spread_expr,
            .named_arg,
            .trailing_block,
            .juxtaposition,
            .self_block,
            .break_expr,
            .continue_expr,
            .undef_literal,
            .default_value,
            .inferred_type,
            .intrinsic_expr,
            .library_decl,
            .framework_decl,
            .function_type_expr,
            .closure_type_expr,
            .tuple_type_expr,
            .return_type_expr,
            .tuple_literal,
            .ufcs_alias,
            .c_import_decl,
            .protocol_decl,
            .open_set_decl,
            .impl_block,
            .ffi_intrinsic_call,
            .runtime_class_decl,
            .jni_env_block,
            .asm_expr,
            .asm_global,
            .context_extend_decl,
            => self.collectErrorSites(node, tags, edges, dyn, enclosing_fd),
        }
    }

    /// Every escape of a failable `body`: the tags it raises and the edges of
    /// the calls whose failure leaves it.
    pub fn collectEscapes(self: ErrorAnalysis, body: *const Node, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool, enclosing_fd: ?*const ast.FnDecl) void {
        self.collectErrorSites(body, tags, edges, dyn, enclosing_fd);
        self.contributeTailCall(body, self.resultType(enclosing_fd), tags, edges, dyn, enclosing_fd);
    }

    /// Every escape of a closure literal's body, which binds its params and env.
    pub fn collectClosureEscapes(self: ErrorAnalysis, lambda: *const ast.Lambda, tags: *std.ArrayList(u32), edges: *std.ArrayList(*const ast.FnDecl), dyn: *bool) void {
        const scope = LocalScope{ .lambda = lambda, .parent = self.locals };
        var nested = self;
        nested.locals = &scope;
        nested.collectEscapes(lambda.body, tags, edges, dyn, null);
    }

    /// Whole-program fix-point that converges each bare-`!` function's inferred
    /// error set — `-> !` and value-carrying `-> (T..., !)` alike — and
    /// materialises the converged set as that declaration's channel TypeId.
    /// Runs after `scanDecls` (ASTs + named error sets registered) and before
    /// body lowering, so every later check reads the materialised channel. Also
    /// emits the empty-inferred warning.
    pub fn convergeInferredErrorSets(self: ErrorAnalysis) void {
        const Node_ = struct {
            fd: *const ast.FnDecl,
            /// The smallest name that selects this declaration — the spelling
            /// the empty-inferred warning names it by.
            name: []const u8,
            tags: std.ArrayList(u32),
            edges: std.ArrayList(*const ast.FnDecl),
            rt: ?*const Node,
            // Module the function is written in. `rt.span` is an offset into
            // THAT file, and this whole-program pass runs with whatever
            // ambient source file the previous phase left behind.
            source_file: ?[]const u8,
            // The body escapes through a channel that cannot be named (a `try`
            // of a closure value or a checked assertion, a `raise` of a
            // computed tag, a call whose callee names neither a declaration
            // nor a closed channel), so it genuinely propagates a dynamic
            // error even when no concrete tag converges. Suppresses the
            // empty-set "drop the `!`" warning, and makes the channel the
            // DYNAMIC one: a merge over a channel nobody can name is not the
            // set the body escapes.
            dyn: bool,
            // `main`'s `!` is the program's top error channel, and a
            // protocol-impl method's `!` is dictated by the contract — e.g.
            // `Io.suspendRaw` — so a non-raising body is not a "drop the `!`"
            // case for either.
            suppress_empty_warning: bool,
        };
        var work = std.AutoHashMap(imports.DeclId, Node_).init(self.l.alloc);
        defer work.deinit();

        {
            const saved = self.l.lexicalContext();
            defer self.l.restoreLexicalContext(saved);
            const authors = self.functionAuthors();
            defer self.l.alloc.free(authors);
            for (authors) |e| {
                const fd = e.decl;
                if (!Lowering.astChannelIsInferred(fd.return_type)) continue;
                const suppressed = std.mem.eql(u8, e.name, "main") or self.l.impl_method_names.contains(e.name);
                const id = e.id;
                var tags = std.ArrayList(u32).empty;
                var edges = std.ArrayList(*const ast.FnDecl).empty;
                var dyn = false;
                self.l.setFunctionContext(fd);
                self.collectEscapes(fd.body, &tags, &edges, &dyn, fd);
                work.put(id, .{
                    .fd = fd,
                    .name = e.name,
                    .tags = tags,
                    .edges = edges,
                    .rt = fd.return_type,
                    .source_file = fd.body.source_file,
                    .dyn = dyn,
                    .suppress_empty_warning = suppressed,
                }) catch {};
            }
        }

        // Union edge contributions until no set grows (monotone → terminates).
        var changed = true;
        while (changed) {
            changed = false;
            var wit = work.iterator();
            while (wit.next()) |we| {
                for (we.value_ptr.edges.items) |callee_fd| {
                    const callee_tags: []const u32 = blk: {
                        const callee_id = self.l.declId(.{ .fn_decl = callee_fd }, callee_fd.body.source_file);
                        if (work.getPtr(callee_id)) |cc| {
                            // A callee whose merge is non-static makes this
                            // node's merge non-static.
                            if (cc.dyn and !we.value_ptr.dyn) {
                                we.value_ptr.dyn = true;
                                changed = true;
                            }
                            break :blk cc.tags.items;
                        }
                        break :blk self.l.declaredChannelTags(callee_fd);
                    };
                    for (callee_tags) |t| {
                        if (!Lowering.containsTag(we.value_ptr.tags.items, t)) {
                            we.value_ptr.tags.append(self.l.alloc, t) catch {};
                            changed = true;
                        }
                    }
                }
            }
        }

        // Store the converged sets (sorted), materialise them, and warn on
        // empty inferred sets. Hash order is not source order — order by the
        // return-type span so the diagnostics read top-to-bottom and stay
        // identical across implementations.
        const Entry = struct { id: imports.DeclId, node: *const Node_ };
        var entries = std.ArrayList(Entry).empty;
        defer entries.deinit(self.l.alloc);
        var sit = work.iterator();
        while (sit.next()) |se| {
            entries.append(self.l.alloc, .{ .id = se.key_ptr.*, .node = se.value_ptr }) catch {};
        }
        std.mem.sort(Entry, entries.items, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                // A function with no return-type node never warns; order it by
                // name so the sort stays total regardless.
                const a_start: u32 = if (a.node.rt) |rt| rt.span.start else std.math.maxInt(u32);
                const b_start: u32 = if (b.node.rt) |rt| rt.span.start else std.math.maxInt(u32);
                if (a_start != b_start) return a_start < b_start;
                return std.mem.lessThan(u8, a.node.name, b.node.name);
            }
        }.lessThan);

        const saved_file = self.l.lexicalContext();
        defer self.l.restoreLexicalContext(saved_file);

        for (entries.items) |se| {
            const sorted = self.l.alloc.dupe(u32, se.node.tags.items) catch continue;
            std.mem.sort(u32, sorted, {}, std.sort.asc(u32));
            self.l.inferred_error_sets.put(se.id, sorted) catch {};
            if (se.node.dyn) self.l.materialiseDynChannel(se.node.fd) else self.l.materialiseInferredChannel(se.node.fd, sorted);
            const whole_return_is_channel = Lowering.astChannelNode(se.node.rt) == se.node.rt;
            if (sorted.len == 0 and whole_return_is_channel and !se.node.dyn and !se.node.suppress_empty_warning) {
                if (self.l.diagnostics) |diags| {
                    if (se.node.rt) |rt| {
                        self.l.setCurrentSourceFile(se.node.source_file orelse saved_file.source_file);
                        diags.addFmt(.warn, rt.span, "function '{s}' is declared `!` but never errors — drop the `!`", .{se.node.name});
                    }
                }
            }
        }
    }

    /// Whole-program union of each bare-`!` closure/fn-type SHAPE's escape set
    /// Walks every function body for closure literals;
    /// each bare-`!` failable literal contributes its raises (+ `try named_fn()`
    /// edges, resolved against their declarations' converged sets) to the node shared
    /// by all occurrences of its value-signature shape. A `try slot(x)` against
    /// any matching-shape slot then widens against this union.
    pub fn convergeClosureShapeSets(self: ErrorAnalysis) void {
        // Pin the visibility context to each fn's DEFINING module
        // (body.source_file, stamped by resolveImports) — a closure literal's
        // param/return annotations must resolve where the fn is written, not
        // against whatever module the previous pipeline phase happened to
        // leave as the ambient context.
        const saved = self.l.lexicalContext();
        defer self.l.restoreLexicalContext(saved);
        const authors = self.functionAuthors();
        defer self.l.alloc.free(authors);
        for (authors) |author| {
            self.l.setFunctionContext(author.decl);
            self.collectClosureShapes(author.decl.body);
        }
    }

    /// Recurse the AST collecting closure-literal shape contributions. Unlike
    /// `collectErrorSites`, this descends THROUGH function boundaries (a nested
    /// closure is its own shape, and may itself contain closures). The
    /// per-literal recording (`recordClosureShape`) stays in `Lowering`.
    fn collectClosureShapes(self: ErrorAnalysis, node: *const Node) void {
        switch (node.data) {
            .lambda => |lam| {
                self.l.recordClosureShape(&lam);
                for (lam.env) |field| self.collectClosureShapes(field.value);
                self.collectClosureShapes(lam.body);
            },
            .trailing_block => |tb| self.collectClosureShapes(tb.lambda),
            // A function a body declares, a method included, registers only
            // when the body lowers, so no author walk of its own reaches it.
            .fn_decl => |fd| self.collectClosureShapes(fd.body),
            .struct_decl => |sd| for (sd.methods) |m| self.collectClosureShapes(m),
            .block => |b| for (b.stmts) |s| self.collectClosureShapes(s),
            .if_expr => |ie| {
                self.collectClosureShapes(ie.condition);
                self.collectClosureShapes(ie.then_branch);
                if (ie.else_branch) |eb| self.collectClosureShapes(eb);
            },
            .while_expr => |w| {
                self.collectClosureShapes(w.condition);
                self.collectClosureShapes(w.body);
            },
            .for_expr => |f| {
                for (f.iterables) |it| {
                    self.collectClosureShapes(it.expr);
                    if (it.range_end) |re| self.collectClosureShapes(re);
                }
                self.collectClosureShapes(f.body);
            },
            .return_expr => |r| if (r.value) |v| self.collectClosureShapes(v),
            .raise_expr => |rs| self.collectClosureShapes(rs.tag),
            .var_decl => |v| if (v.value) |val| self.collectClosureShapes(val),
            .const_decl => |c| self.collectClosureShapes(c.value),
            .destructure_decl => |d| self.collectClosureShapes(d.value),
            .assignment => |a| {
                self.collectClosureShapes(a.target);
                self.collectClosureShapes(a.value);
            },
            .multi_assign => |m| {
                for (m.targets) |t| self.collectClosureShapes(t);
                for (m.values) |v| self.collectClosureShapes(v);
            },
            .call => |c| {
                self.collectClosureShapes(c.callee);
                for (c.args) |a| self.collectClosureShapes(a);
            },
            .binary_op => |b| {
                self.collectClosureShapes(b.lhs);
                self.collectClosureShapes(b.rhs);
            },
            .unary_op => |u| self.collectClosureShapes(u.operand),
            .deref_expr => |d| self.collectClosureShapes(d.operand),
            .force_unwrap => |fu| self.collectClosureShapes(fu.operand),
            .null_coalesce => |nc| {
                self.collectClosureShapes(nc.lhs);
                self.collectClosureShapes(nc.rhs);
            },
            .field_access => |fa| self.collectClosureShapes(fa.object),
            .index_expr => |ix| {
                self.collectClosureShapes(ix.object);
                self.collectClosureShapes(ix.index);
            },
            .spread_expr => |s| self.collectClosureShapes(s.operand),
            .try_expr => |te| self.collectClosureShapes(te.operand),
            .catch_expr => |ce| {
                self.collectClosureShapes(ce.operand);
                self.collectClosureShapes(ce.body);
            },
            .defer_stmt => |d| self.collectClosureShapes(d.expr),
            .push_stmt => |p| {
                self.collectClosureShapes(p.context_expr);
                self.collectClosureShapes(p.body);
            },
            .array_literal => |al| for (al.elements) |el| self.collectClosureShapes(el),
            .tuple_literal => |tl| for (tl.elements) |el| self.collectClosureShapes(el.value),
            .match_expr => |me| {
                self.collectClosureShapes(me.subject);
                for (me.arms) |arm| self.collectClosureShapes(arm.body);
            },
            .chained_comparison => |cc| for (cc.operands) |o| self.collectClosureShapes(o),
            .slice_expr => |se| {
                self.collectClosureShapes(se.object);
                if (se.start) |s| self.collectClosureShapes(s);
                if (se.end) |e| self.collectClosureShapes(e);
            },
            .postfix_cast => |pc| self.collectClosureShapes(pc.operand),
            .named_arg => |na| self.collectClosureShapes(na.value),
            .struct_literal => |sl| {
                for (sl.field_inits) |fi| self.collectClosureShapes(fi.value);
                if (sl.init_block) |ib| self.collectClosureShapes(ib);
            },
            .juxtaposition => |jx| {
                self.collectClosureShapes(jx.expr);
                for (jx.env) |field| self.collectClosureShapes(field.value);
                self.collectClosureShapes(jx.block);
                if (jx.init_block) |ib| self.collectClosureShapes(ib);
            },
            .self_block => |sb| {
                self.collectClosureShapes(sb.operand);
                self.collectClosureShapes(sb.block);
            },
            .ffi_intrinsic_call => |fc| for (fc.args) |a| self.collectClosureShapes(a),
            .jni_env_block => |eb| {
                self.collectClosureShapes(eb.env);
                self.collectClosureShapes(eb.body);
            },
            .asm_expr => |ae| for (ae.operands) |op| self.collectClosureShapes(op.payload),
            .comptime_expr => |ce| self.collectClosureShapes(ce.expr),
            .insert_expr => |ie| self.collectClosureShapes(ie.expr),
            .root,
            .match_arm,
            .param,
            .enum_decl,
            .union_decl,
            .error_set_decl,
            .error_directive,
            .import_decl,
            .namespace_decl,
            .scope_decl,
            .spread_decl,
            .library_decl,
            .framework_decl,
            .ufcs_alias,
            .c_import_decl,
            .protocol_decl,
            .open_set_decl,
            .impl_block,
            .runtime_class_decl,
            .asm_global,
            .context_extend_decl,
            .type_expr,
            .array_type_expr,
            .slice_type_expr,
            .parameterized_type_expr,
            .pointer_type_expr,
            .many_pointer_type_expr,
            .optional_type_expr,
            .error_type_expr,
            .pack_index_type_expr,
            .function_type_expr,
            .closure_type_expr,
            .tuple_type_expr,
            .return_type_expr,
            .inferred_type,
            .int_literal,
            .float_literal,
            .bool_literal,
            .string_literal,
            .char_literal,
            .identifier,
            .enum_literal,
            .null_literal,
            .undef_literal,
            .default_value,
            .caller_site,
            .comptime_pack_ref,
            .intrinsic_expr,
            .break_expr,
            .continue_expr,
            => {},
        }
    }
};
