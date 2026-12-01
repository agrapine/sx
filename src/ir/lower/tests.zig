const std = @import("std");
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const mod_mod = @import("../module.zig");
const contracts = @import("../../contracts.zig");

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const FuncId = inst_mod.FuncId;
const GlobalId = inst_mod.GlobalId;
const Function = inst_mod.Function;

const lower = @import("../lower.zig");
const Lowering = lower.Lowering;

/// Walk the expanded AST and collect every `@test(...)` declaration authored
/// in a file targeted by `sx test`. Synthesizes an internal `fn_decl`
/// (`__sx_test_body_<N> :: () -> !`) for each active test so error-set
/// convergence, error-flow checks, unknown-type checks, and `@caller` site
/// indexing cover test bodies identically to regular functions.
///
/// In non-test builds (`!isTestMode()`), returns an empty slice and touches
/// nothing — `@test` blocks carry zero compile-time or binary cost.
pub fn collectActiveTests(self: *Lowering, expanded: []const *const Node) []const *const Node {
    if (!self.isTestMode()) return &.{};

    var out = std.ArrayList(*const Node).empty;
    var namespaces = ast.DeclLists.init(self.alloc);
    defer namespaces.deinit();
    var seen_tests = std.AutoHashMap(*const Node, void).init(self.alloc);
    defer seen_tests.deinit();
    var scope_stack = std.ArrayList([]const u8).empty;
    defer scope_stack.deinit(self.alloc);

    collectIn(self, expanded, &namespaces, &seen_tests, &scope_stack, &out);
    return out.toOwnedSlice(self.alloc) catch @panic("out of memory");
}

fn collectIn(
    self: *Lowering,
    decls: []const *const Node,
    namespaces: *ast.DeclLists,
    seen_tests: *std.AutoHashMap(*const Node, void),
    scope_stack: *std.ArrayList([]const u8),
    out: *std.ArrayList(*const Node),
) void {
    for (decls) |decl| {
        switch (decl.data) {
            .namespace_decl => |ns| {
                if (namespaces.enter(ns.decls)) {
                    collectIn(self, ns.decls, namespaces, seen_tests, scope_stack, out);
                }
            },
            .scope_decl => |sc| {
                scope_stack.append(self.alloc, sc.name) catch @panic("out of memory");
                collectIn(self, sc.decls, namespaces, seen_tests, scope_stack, out);
                _ = scope_stack.pop();
            },
            .test_decl => |td| {
                if ((seen_tests.getOrPut(decl) catch @panic("out of memory")).found_existing) continue;
                const file = decl.source_file orelse self.main_file.?;
                if (!self.isTestTargetFile(file)) continue;

                const idx = self.collected_tests.items.len;
                const body_fn_name = std.fmt.allocPrint(self.alloc, "__sx_test_body_{d}", .{idx}) catch @panic("out of memory");
                const scope_name = joinScopes(self.alloc, scope_stack.items);
                const line = computeLineNumber(self, file, td.name_span.start);

                // Synthesize `-> !` (inferred pure failable error channel).
                const err_ret = self.alloc.create(Node) catch @panic("out of memory");
                err_ret.* = .{
                    .span = decl.span,
                    .source_file = decl.source_file,
                    .lexical_block = decl.lexical_block,
                    .data = .{ .error_type_expr = .{} },
                };

                const fn_node = self.alloc.create(Node) catch @panic("out of memory");
                fn_node.* = .{
                    .span = decl.span,
                    .source_file = decl.source_file,
                    .lexical_block = decl.lexical_block,
                    .data = .{ .fn_decl = .{
                        .name = body_fn_name,
                        .params = &.{},
                        .return_type = err_ret,
                        .body = td.body,
                        .name_span = td.name_span,
                        .is_test_body = true,
                    } },
                };

                self.collected_tests.append(self.alloc, .{
                    .name = td.name,
                    .scope = scope_name,
                    .file = file,
                    .line = line,
                    .stage = td.stage,
                    .check_leaks = td.check_leaks,
                    .serial = td.serial,
                    .skip = td.skip,
                    .body_fn_name = body_fn_name,
                    .body_decl_node = fn_node,
                    .fn_decl = &fn_node.data.fn_decl,
                }) catch @panic("out of memory");

                out.append(self.alloc, fn_node) catch @panic("out of memory");
            },
            else => {},
        }
    }
}

fn joinScopes(alloc: std.mem.Allocator, scopes: []const []const u8) []const u8 {
    if (scopes.len == 0) return "";
    if (scopes.len == 1) return scopes[0];
    var total: usize = scopes.len - 1;
    for (scopes) |s| total += s.len;
    const buf = alloc.alloc(u8, total) catch @panic("out of memory");
    var pos: usize = 0;
    for (scopes, 0..) |s, i| {
        if (i > 0) {
            buf[pos] = '.';
            pos += 1;
        }
        @memcpy(buf[pos .. pos + s.len], s);
        pos += s.len;
    }
    return buf;
}

fn computeLineNumber(self: *const Lowering, file: []const u8, byte_offset: u32) i32 {
    const src = self.import_sources.?.get(file).?;
    const limit = @min(@as(usize, byte_offset), src.len);
    var line: i32 = 1;
    for (src[0..limit]) |ch| {
        if (ch == '\n') line += 1;
    }
    return line;
}

/// Lower every active test body, synthesize its uniform `() -> i32` thunk
/// (`0` = pass, `1` = fail, `2` = skip), register it in `module.compiled_tests`,
/// and populate the static `@TestEntry` table backing `@tests()`.
pub fn lowerTests(self: *Lowering) void {
    if (!self.isTestMode()) return;

    const slice_info = self.ensureTestEntriesSliceGlobal() orelse return;
    const entry_ty = self.module.types.findByName(self.module.types.internString("@TestEntry")) orelse return;

    // Resolve and force-lower `test.__sx_test_handle_error(errName: string, payload: any) -> i32`
    // from `modules/std/test.sx` if present.
    const handle_err_fid: ?FuncId = resolveTestErrorHandler(self);

    const entry_fields = self.module.types.get(entry_ty).@"struct".fields;
    const skip_opt_ty = entry_fields[7].ty;
    const fn_opt_ty = entry_fields[8].ty;
    const fn_child_ty = self.module.types.get(fn_opt_ty).optional.child;

    const n = self.collected_tests.items.len;
    const entry_vals = self.alloc.alloc(inst_mod.ConstantValue, n) catch @panic("out of memory");

    for (self.collected_tests.items, 0..) |ct, idx| {
        const saved_ctx = self.lexicalContext();
        self.setDeclarationContext(ct.body_decl_node);
        self.lazyLowerFunction(ct.body_fn_name);
        self.restoreLexicalContext(saved_ctx);

        const body_fid = self.declFuncId(ct.fn_decl) orelse self.resolveFuncByName(ct.body_fn_name) orelse continue;
        const thunk_fid = emitTestThunk(self, idx, ct.file, body_fid, handle_err_fid);

        self.module.compiled_tests.append(self.alloc, .{
            .name = ct.name,
            .scope = ct.scope,
            .file = ct.file,
            .line = ct.line,
            .stage = ct.stage,
            .check_leaks = ct.check_leaks,
            .serial = ct.serial,
            .skip = ct.skip,
            .thunk_fid = thunk_fid,
        }) catch @panic("out of memory");

        const fields = self.alloc.alloc(inst_mod.ConstantValue, 9) catch @panic("out of memory");
        fields[0] = .{ .string = self.module.types.internString(ct.name) };
        fields[1] = .{ .string = self.module.types.internString(ct.scope) };
        fields[2] = .{ .string = self.module.types.internString(ct.file) };
        fields[3] = .{ .int = ct.line };
        fields[4] = .{ .int = @intFromEnum(ct.stage) };
        fields[5] = .{ .boolean = ct.check_leaks };
        fields[6] = .{ .boolean = ct.serial };
        fields[7] = if (ct.skip) |reason|
            self.someConstant(.string, .{ .string = self.module.types.internString(reason) })
        else
            self.nullConstant(skip_opt_ty);
        fields[8] = if (ct.stage == .comptime_)
            self.nullConstant(fn_opt_ty)
        else
            self.someConstant(fn_child_ty, .{ .func_ref = thunk_fid });
        entry_vals[idx] = .{ .aggregate = fields };
    }

    if (n > 0) {
        const arr_ty = self.module.types.intern(.{ .array = .{
            .element = entry_ty,
            .length = @intCast(n),
        } });
        const arr_name = self.module.types.internString("__sx_test_entries_arr");
        const arr_gid = self.module.addGlobal(.{
            .name = arr_name,
            .ty = arr_ty,
            .init_val = .{ .aggregate = entry_vals },
            .is_const = true,
            .is_extern = false,
        });

        const slice_fields = self.alloc.alloc(inst_mod.ConstantValue, 2) catch @panic("out of memory");
        slice_fields[0] = .{ .global_ref = arr_gid };
        slice_fields[1] = .{ .int = @intCast(n) };
        self.module.globals.items[slice_info.gid.index()].init_val = .{ .aggregate = slice_fields };
    }
}

fn resolveTestErrorHandler(self: *Lowering) ?FuncId {
    const table = self.program_index.decl_table orelse return null;
    const contract = contracts.find("@TestEntry") orelse return null;
    for (table.environments.items) |env| {
        if (!contracts.declaredIn(self.alloc, contract, env.source, self.stdlib_paths)) continue;
        if (env.names.get("__sx_test_handle_error")) |decl_id| {
            const raw = table.get(decl_id).ref orelse continue;
            const fd = switch (raw) {
                .fn_decl => |f| f,
                else => continue,
            };
            const saved = self.lexicalContext();
            self.setAuthorContext(decl_id);
            if (self.declFuncId(fd)) |fid| {
                self.lowerFunctionBodyInto(fd, fid, "__sx_test_handle_error");
                self.restoreLexicalContext(saved);
                return fid;
            }
            self.restoreLexicalContext(saved);
            return null;
        }
    }
    return null;
}

/// Emit `__sx_test_thunk_<idx>() -> i32`:
///   - calls `__sx_test_body_<idx>()`
///   - if error tag == 0 → returns 0 (pass)
///   - else calls `__sx_test_handle_error(@errorName(e), @errorPayload(e)) -> i32`
///     (which prints unhandled error + trace, or records skip reason, and clears trace)
fn emitTestThunk(
    self: *Lowering,
    idx: usize,
    source_file: []const u8,
    body_fid: FuncId,
    handle_err_fid: ?FuncId,
) FuncId {
    const saved_cursor = self.builder.cursor;
    defer self.builder.cursor = saved_cursor;

    const thunk_name = std.fmt.allocPrint(self.alloc, "__sx_test_thunk_{d}", .{idx}) catch @panic("out of memory");
    const name_id = self.module.types.internString(thunk_name);

    var params = std.ArrayList(Function.Param).empty;
    if (self.implicit_ctx_enabled) {
        params.append(self.alloc, .{
            .name = self.module.types.internString("__sx_ctx"),
            .ty = self.module.types.ptrTo(.void),
        }) catch @panic("out of memory");
    }
    const owned_params = params.toOwnedSlice(self.alloc) catch @panic("out of memory");

    const thunk_fid = self.builder.beginFunction(name_id, owned_params, .i32);
    defer self.builder.finalize();
    const thunk_fn = self.module.getFunctionMut(thunk_fid);
    thunk_fn.linkage = .internal;
    thunk_fn.call_conv = .default;
    thunk_fn.has_implicit_ctx = self.implicit_ctx_enabled;
    thunk_fn.source_file = source_file;

    const entry_bb = self.builder.appendBlock(self.module.types.internString("entry"), &.{});
    self.builder.switchToBlock(entry_bb);

    const body_fn = self.module.getFunction(body_fid);
    const body_ret_ty = body_fn.ret;
    const body_wants_ctx = body_fn.has_implicit_ctx;

    const call_args: []const Ref = if (body_wants_ctx and self.implicit_ctx_enabled)
        self.alloc.dupe(Ref, &.{Ref.fromIndex(0)}) catch @panic("out of memory")
    else
        &.{};
    const err_val = self.builder.emit(.{ .call = .{ .callee = body_fid, .args = call_args } }, body_ret_ty);

    if (self.errorChannelOf(body_ret_ty) == null) {
        self.builder.ret(self.builder.constInt(0, .i32), .i32);
        return thunk_fid;
    }

    const is_err = self.builder.emit(.{ .cmp_ne = .{
        .lhs = err_val,
        .rhs = self.builder.constInt(0, body_ret_ty),
    } }, .bool);

    const ok_bb = self.builder.appendBlock(self.module.types.internString("test.ok"), &.{});
    const err_bb = self.builder.appendBlock(self.module.types.internString("test.err"), &.{});
    self.builder.condBr(is_err, err_bb, &.{}, ok_bb, &.{});

    self.builder.switchToBlock(ok_bb);
    self.builder.ret(self.builder.constInt(0, .i32), .i32);

    self.builder.switchToBlock(err_bb);
    if (handle_err_fid) |hfid| {
        const err_name = self.builder.emit(.{ .error_name_get = .{ .operand = err_val } }, .string);
        const err_pay = self.builder.emit(.{ .error_payload_view = .{ .operand = err_val } }, .any);
        const hfn = self.module.getFunction(hfid);
        var hargs = std.ArrayList(Ref).empty;
        defer hargs.deinit(self.alloc);
        if (hfn.has_implicit_ctx and self.implicit_ctx_enabled) {
            hargs.append(self.alloc, Ref.fromIndex(0)) catch @panic("out of memory");
        }
        hargs.append(self.alloc, err_name) catch @panic("out of memory");
        hargs.append(self.alloc, err_pay) catch @panic("out of memory");
        const code = self.builder.emit(.{
            .call = .{ .callee = hfid, .args = self.alloc.dupe(Ref, hargs.items) catch @panic("out of memory") },
        }, .i32);
        self.builder.ret(code, .i32);
    } else {
        self.builder.ret(self.builder.constInt(1, .i32), .i32);
    }

    return thunk_fid;
}
