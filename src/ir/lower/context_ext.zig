//! Context extension — `@context.extend` collection pass
//! (design/context-extension.md).
//!
//! Gathers every `@context.extend` declaration across the compilation into
//! `ProgramIndex.context_extensions`, sorted by (declaring module path, field
//! name), and validates:
//!   - one flat program-global namespace — a field name declared twice
//!     (or colliding with a field of the declared `Context` struct) is a
//!     hard error naming both declaration sites.
//!   - a declaration without a default is an error (the default context
//!     must be constructible before `main` runs).
//!
//! The pass runs UNCONDITIONALLY — also in no-context builds, where the
//! declarations are inert but the collected list still powers the
//! registered-field diagnostic.
//!
//! `assembleContext` (run after `scanDecls`, once every named type is
//! registered) then APPENDS the valid entries' fields to the registered
//! `Context` struct type — `findByName("Context")` stays the single
//! authority, so push lowering, field access, the hidden-param typing, the
//! comptime VM, and reflection all follow the assembled layout with no
//! further plumbing. Each field's type resolves in its DECLARING module's
//! visibility context. `kDefaultContext` emission
//! (`emitDefaultContextGlobal`) walks the assembled fields by name.

const std = @import("std");
const ast = @import("../../ast.zig");
const Node = ast.Node;
const program_index_mod = @import("../program_index.zig");
const ContextFieldDecl = program_index_mod.ContextFieldDecl;
const errors = @import("../../errors.zig");
const types_mod = @import("../types.zig");
const inst_mod = @import("../inst.zig");

const lower = @import("../lower.zig");
const Lowering = lower.Lowering;

/// Program-index collection pass for `@context.extend` (pass 0a family; runs
/// from `lowerRoot` right after `adoptContextMode`, before `scanDecls`).
pub fn collectContextExtensions(self: *Lowering, decls: []const *const Node) void {
    var entries = std.ArrayList(ContextFieldDecl).empty;
    // The flat decl list dedups by node identity, but a module reachable both
    // flat and through a namespace wrapper contributes its decls twice to the
    // walk — dedup by node identity here so one declaration is one entry.
    var seen_nodes = std.AutoHashMap(*const Node, void).init(self.alloc);
    defer seen_nodes.deinit();
    var namespaces = ast.DeclLists.init(self.alloc);
    defer namespaces.deinit();
    gatherEntries(self, decls, &entries, &seen_nodes, &namespaces);
    if (entries.items.len == 0) return;

    // Deterministic order: (declaring module path, field name). Stable, so a
    // same-module duplicate keeps its source order for the collision error.
    std.sort.insertion(ContextFieldDecl, entries.items, {}, entryLessThan);

    const ext = entries.toOwnedSlice(self.alloc) catch return;
    self.program_index.context_extensions = ext;

    const diags = self.diagnostics orelse return;

    // Defaults are mandatory.
    for (ext) |*e| {
        if (e.default_expr != null) continue;
        e.valid = false;
        self.context_structural_error = true;
        diags.addFmtInFile(.err, e.module_path, e.span, "@context.extend '{s}' has no default value — the default context must be constructible before `main` runs", .{e.name});
    }

    // One flat namespace. The first declaration of a name in sorted order
    // wins the role of "declared here" note; every later same-name
    // declaration is the error site.
    var first_by_name = std.StringHashMap(usize).init(self.alloc);
    defer first_by_name.deinit();
    for (ext, 0..) |*e, i| {
        const gop = first_by_name.getOrPut(e.name) catch continue;
        if (!gop.found_existing) {
            gop.value_ptr.* = i;
            continue;
        }
        const first = ext[gop.value_ptr.*];
        e.valid = false;
        ext[gop.value_ptr.*].valid = false;
        self.context_structural_error = true;
        const id = diags.addFmtId(.err, e.span, "duplicate context field '{s}': the Context namespace is program-global and flat — every field name must be declared exactly once", .{e.name});
        // addFmtId reads the ambient current_source_file; pin the primary to
        // the colliding decl's file and the note to the first decl's file.
        pinDiagnosticFile(diags, id, e.module_path);
        const saved = diags.current_source_file;
        diags.current_source_file = first.module_path;
        diags.addNoteFmt(id, first.span, "'{s}' first declared here, by {s}", .{ first.name, first.module_path });
        diags.current_source_file = saved;
    }

    // Collision with a field the declared `Context` struct already carries.
    if (findContextStructDecl(self.alloc, decls)) |ctx| {
        for (ext) |*e| {
            for (ctx.decl.field_names) |fname| {
                if (!std.mem.eql(u8, e.name, fname)) continue;
                e.valid = false;
                self.context_structural_error = true;
                const id = diags.addFmtId(.err, e.span, "duplicate context field '{s}': the builtin Context struct already declares it", .{e.name});
                pinDiagnosticFile(diags, id, e.module_path);
                const saved = diags.current_source_file;
                diags.current_source_file = ctx.node.source_file orelse self.main_file orelse "";
                diags.addNoteFmt(id, ctx.node.span, "the Context struct declaring '{s}' is here", .{fname});
                diags.current_source_file = saved;
            }
        }
    }
}

/// Context fields form one program-wide layout; field types resolve where authored.
pub fn assembleContext(self: *Lowering) void {
    _ = assembleContextImpl(self, .final);
}

/// Best-effort EARLY assembly, for comptime evaluation that runs DURING
/// `scanDecls` (a type-fn const) — its body may read `context.allocator`,
/// which must resolve against the ASSEMBLED layout. Early mode is strictly
/// quieter than the pass-1a' call: if anything is not yet registered
/// (Context itself, or any extension's type), it changes NOTHING and emits
/// NOTHING — the final call assembles and diagnoses.
pub fn assembleContextEarly(self: *Lowering) void {
    _ = assembleContextImpl(self, .early);
}

/// Early assembly that REPORTS completeness: true once the registered Context
/// carries every valid extension, so a scheduled evaluation knows whether the
/// layout it is about to read is the final one. The expansion worklist has
/// already established that no undecided driver can still declare a field;
/// what can still be missing is a field's TYPE, which a taken group may yet
/// declare — so a false here is a wait, not a verdict.
pub fn assembleContextIfReady(self: *Lowering) bool {
    return assembleContextImpl(self, .early);
}

fn assembleContextImpl(self: *Lowering, mode: enum { early, final }) bool {
    if (!self.implicit_ctx_enabled) return true;
    const ext = self.program_index.context_extensions;
    const tbl = &self.module.types;
    const ctx_ty = tbl.findByName(tbl.internString("Context")) orelse return false;
    const info = tbl.get(ctx_ty);
    if (info != .@"struct") return false;
    if (ext.len == 0) {
        self.context_assembled = true;
        return true;
    }

    // RECONCILING, not once-only: the Context struct decl can be
    // RE-REGISTERED after an early assembly (per-source re-registration in
    // the scan loop re-derives the TypeInfo from the — empty — declaration,
    // wiping appended fields). Every call re-appends whatever valid
    // extensions the CURRENT TypeInfo is missing; with none missing it is a
    // cheap no-op. Convergent: same fields, same order, every time.
    var fields = std.ArrayList(types_mod.TypeInfo.StructInfo.Field).empty;
    fields.appendSlice(self.alloc, info.@"struct".fields) catch return false;
    var appended = false;
    for (ext) |e| {
        if (!e.valid) continue;
        const name_id = tbl.internString(e.name);
        var present = false;
        for (info.@"struct".fields) |f| {
            if (f.name == name_id) {
                present = true;
                break;
            }
        }
        if (present) continue;
        // Side-effect-free readiness check BEFORE resolveType — an unknown
        // name in type position registers a silent empty-struct stub, which
        // would bind the field to a zero-size lie. Early mode defers the
        // whole assembly (a later registration may still supply the type);
        // final mode diagnoses and skips the field.
        if (!typeExprReady(self, e.type_expr, mode == .early)) {
            if (mode == .early) return false;
            self.context_structural_error = true;
            if (self.diagnostics) |d|
                d.addFmtInFile(.err, e.module_path, e.type_expr.span, "cannot resolve the type of context field '{s}'", .{e.name});
            continue;
        }
        const fty = self.resolveTypeInEnvironment(self.environmentForSource(e.module_path), e.type_expr);
        if (fty == .unresolved) {
            if (mode == .early) return false;
            self.context_structural_error = true;
            if (self.diagnostics) |d|
                d.addFmtInFile(.err, e.module_path, e.type_expr.span, "cannot resolve the type of context field '{s}'", .{e.name});
            continue;
        }
        fields.append(self.alloc, .{
            .name = tbl.internString(e.name),
            .ty = fty,
        }) catch return false;
        appended = true;
    }

    if (appended) {
        var assembled = info;
        assembled.@"struct".fields = fields.toOwnedSlice(self.alloc) catch return false;
        // A field append changes neither the display name nor the nominal id —
        // the struct's intern key — so this is the sanctioned in-place update.
        tbl.updatePreservingKey(ctx_ty, assembled);
    }
    self.context_assembled = true;
    return true;
}

/// Is `node` a type expression whose NAME LEAVES are all registered — checked
/// WITHOUT resolving (resolveType registers stubs for unknown names)?
/// `strict` (early mode): an unrecognized node shape counts as NOT ready, so
/// early assembly defers rather than guessing. Non-strict (final mode): only
/// the common name-leaf shapes are validated; exotic shapes pass through to
/// resolveType, which is authoritative by then.
fn typeExprReady(self: *Lowering, node: *const Node, strict: bool) bool {
    return switch (node.data) {
        .type_expr => |te| typeNameKnown(self, te.name),
        .identifier => |id| typeNameKnown(self, id.name),
        .optional_type_expr => |o| typeExprReady(self, o.inner_type, strict),
        .pointer_type_expr => |p| typeExprReady(self, p.pointee_type, strict),
        .many_pointer_type_expr => |mp| typeExprReady(self, mp.element_type, strict),
        .slice_type_expr => |s| typeExprReady(self, s.element_type, strict),
        .array_type_expr => |a| typeExprReady(self, a.element_type, strict),
        .parameterized_type_expr => |p| blk: {
            if (!typeNameKnown(self, p.name)) break :blk false;
            for (p.args) |arg| {
                if (!typeExprReady(self, arg, strict)) break :blk false;
            }
            break :blk true;
        },
        else => !strict,
    };
}

/// Is `name` a registered type name — primitive, nominal, alias, or generic
/// template? Read-only (never registers anything).
fn typeNameKnown(self: *Lowering, name: []const u8) bool {
    const TypeResolver = @import("../type_resolver.zig").TypeResolver;
    if (TypeResolver.resolvePrimitive(name) != null) return true;
    const tbl = &self.module.types;
    if (tbl.findByName(tbl.internString(name)) != null) return true;
    if (self.program_index.contains(.type_alias, name)) return true;
    if (self.program_index.contains(.struct_template, name)) return true;
    return false;
}

pub const ContextFieldRef = struct { index: u32, ty: types_mod.TypeId };

/// Attach the registered `@context.extend` field list (name, declared type
/// spelling, declaring module) as a note under the primary diagnostic `id`.
/// The registered-field enumeration — shared by the no-context error ("what would the
/// context have been?") and the Context unknown-field error ("what fields
/// are there?"). No-op when nothing is registered. Invalid entries are
/// listed too: a field that failed validation is still part of the program's
/// declared surface, and its own error explains why it is unusable.
pub fn noteRegisteredContextFields(self: *Lowering, id: usize) void {
    const diags = self.diagnostics orelse return;
    const ext = self.program_index.context_extensions;
    if (ext.len == 0) return;
    var buf = std.ArrayList(u8).empty;
    buf.appendSlice(self.alloc, "registered context fields:") catch return;
    for (ext) |e| {
        buf.print(self.alloc, "\n    {s}: {s}   — {s}", .{
            e.name, typeSpelling(self, e), e.module_path,
        }) catch return;
    }
    const msg = buf.toOwnedSlice(self.alloc) catch return;
    diags.addNote(id, null, msg);
}

/// The declared type's SOURCE spelling — slice the declaring file's text at
/// the type expression's span (exact to what the author wrote; no type
/// printer needed). "?" when the source is unavailable (unit-test paths
/// without import_sources).
fn typeSpelling(self: *Lowering, e: ContextFieldDecl) []const u8 {
    const diags = self.diagnostics orelse return "?";
    var src: ?[]const u8 = null;
    if (diags.import_sources) |is| {
        if (is.get(e.module_path)) |s| src = s;
    }
    if (src == null and std.mem.eql(u8, e.module_path, diags.file_name)) src = diags.source;
    const s = src orelse return "?";
    const sp = e.type_expr.span;
    if (sp.start <= sp.end and sp.end <= s.len) return s[sp.start..sp.end];
    return "?";
}

/// Resolve a Context field BY NAME against the assembled layout — no
/// compiler-internal access may assume a field index. Null = Context is
/// not a registered struct or carries no such field — callers diagnose; a
/// positional fallback here would be the classic silent-clobber.
pub fn contextFieldByName(self: *Lowering, fname: []const u8) ?ContextFieldRef {
    const tbl = &self.module.types;
    const ctx_ty = tbl.findByName(tbl.internString("Context")) orelse return null;
    const info = tbl.get(ctx_ty);
    if (info != .@"struct") return null;
    for (info.@"struct".fields, 0..) |f, i| {
        if (std.mem.eql(u8, tbl.getString(f.name), fname))
            return .{ .index = @intCast(i), .ty = f.ty };
    }
    return null;
}

/// Serialize the `@context.extend` declaration named `fname`'s default into a
/// static ConstantValue against the assembled field type — the extension
/// half of the `kDefaultContext` initializer. Reuses the global-
/// initializer serializer — defaults are exactly the compile-time-constant
/// class — evaluated in the DECLARING module's visibility context so a
/// default naming the author's own consts resolves there. Null = the default
/// failed to serialize (the serializer already emitted the diagnostic) or
/// the entry is invalid (its collection error is already out). A default
/// folds once, and one that reads itself through `context` is refused.
pub fn contextExtensionDefault(self: *Lowering, fname: []const u8, fty: types_mod.TypeId) ?inst_mod.ConstantValue {
    for (self.program_index.context_extensions) |e| {
        if (!std.mem.eql(u8, e.name, fname)) continue;
        if (!e.valid) return null;
        const de = e.default_expr orelse return null;
        if (self.context_defaults.get(de)) |folded| return folded;
        var folding = self.context_default_frame;
        while (folding) |f| : (folding = f.parent) {
            if (f.value != de) continue;
            if (self.diagnostics) |d|
                d.addFmtInFile(.err, e.module_path, de.span, "the default of context field '{s}' depends on itself", .{e.name});
            return null;
        }
        const frame = Lowering.ConstValueFrame{ .value = de, .parent = self.context_default_frame };
        self.context_default_frame = &frame;
        defer self.context_default_frame = frame.parent;
        const saved = self.lexicalContext();
        defer self.restoreLexicalContext(saved);
        self.setDeclarationContext(de);
        const vd = ast.VarDecl{
            .name = e.name,
            .name_span = e.name_span,
            .type_annotation = @constCast(e.type_expr),
            .value = @constCast(de),
        };
        const value = self.globalInitValue(&vd, fty);
        // A muted fold can fail on what the scan has not registered yet.
        if (value != null or self.diagnostics != null) self.context_defaults.put(self.alloc, de, value) catch @panic("out of memory");
        return value;
    }
    // No declaration for this field — a hand-declared Context struct field
    // (outside std). Not an error here: `emitDefaultContextGlobal` checks
    // `hasContextExtension` first and skips emission for such programs.
    return null;
}

/// Whether `node` reads the builtin `context`: the name, which no local
/// shadows, or a field path under it.
pub fn readsContext(self: *Lowering, node: *const Node) bool {
    var root = node;
    while (root.data == .field_access) root = root.data.field_access.object;
    if (root.data != .identifier or !std.mem.eql(u8, root.data.identifier.name, "context")) return false;
    if (!self.implicit_ctx_enabled) return false;
    if (self.scope) |s| {
        if (s.lookup("context") != null) return false;
    }
    return true;
}

pub const ContextValue = struct { value: inst_mod.ConstantValue, ty: types_mod.TypeId };

/// The default context's value at `path`, a `readsContext` node: every
/// field's folded default, or the part of one the path names. Null when a
/// default does not fold or the path names no field of a struct, which is
/// reported.
pub fn defaultContextValue(self: *Lowering, path: *const Node) ?ContextValue {
    const tbl = &self.module.types;
    const ctx_ty = tbl.findByName(tbl.internString("Context")) orelse return null;
    const fa = switch (path.data) {
        .field_access => |fa| fa,
        else => {
            const fields = self.getStructFields(ctx_ty);
            const values = self.alloc.alloc(inst_mod.ConstantValue, fields.len) catch @panic("out of memory");
            for (fields, values) |f, *value| value.* = contextExtensionDefault(self, tbl.getString(f.name), f.ty) orelse return null;
            return .{ .value = .{ .aggregate = values }, .ty = ctx_ty };
        },
    };
    if (fa.object.data == .identifier) {
        const field = contextFieldByName(self, fa.field) orelse {
            self.reportFieldNotFound(ctx_ty, fa.field, path.span);
            return null;
        };
        return .{ .value = contextExtensionDefault(self, fa.field, field.ty) orelse return null, .ty = field.ty };
    }
    const object = defaultContextValue(self, fa.object) orelse return null;
    if (object.ty.isBuiltin() or tbl.get(object.ty) != .@"struct" or self.isErasedProtocolType(object.ty)) return null;
    const field = switch (self.mentionField(object.ty, fa.field, path.span)) {
        .hit => |hit| hit,
        .private => return null,
        .missing => {
            self.reportFieldNotFound(object.ty, fa.field, path.span);
            return null;
        },
    };
    return switch (object.value) {
        .aggregate => |values| .{ .value = values[field.index], .ty = field.ty },
        .zeroinit => .{ .value = .zeroinit, .ty = field.ty },
        else => null,
    };
}

/// Register, ahead of its scan's global pass, each global a default borrows,
/// so comptime running during the scan can materialize the default context. A
/// global whose declared type is not registered yet waits for that pass.
pub fn registerBorrowedDefaultGlobals(self: *Lowering) void {
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    for (self.program_index.context_extensions) |e| {
        if (!e.valid) continue;
        const de = e.default_expr orelse continue;
        self.setDeclarationContext(de);
        const author = self.unregisteredBorrowedGlobal(de) orelse continue;
        const node = self.program_index.declaration(author.id).node orelse continue;
        const ty = author.raw.var_decl.type_annotation orelse continue;
        self.setDeclarationContext(node);
        if (!typeExprReady(self, ty, true)) continue;
        self.registerGlobalAhead(node);
    }
}

/// Declare each function a `@context.extend` default names, as the module of
/// the default sees the name, so the default folds to its address before the
/// scan reaches the function.
pub fn declareDefaultFunctions(self: *Lowering) void {
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    for (self.program_index.context_extensions) |e| {
        if (!e.valid) continue;
        const de = e.default_expr orelse continue;
        if (de.data != .identifier) continue;
        const name = de.data.identifier.name;
        self.setDeclarationContext(de);
        const env = self.environmentForSource(self.current_source_file) orelse continue;
        const fd = switch (self.selectCallableAuthor(name, env, .non_generic)) {
            .func => |sf| sf.decl,
            .none => self.program_index.lookup(.function, name) orelse continue,
            .ambiguous, .not_callable => continue,
        };
        if (fd.type_params.len > 0 or self.declFuncId(fd) != null) continue;
        self.setFunctionContext(fd);
        self.declareFunction(fd, fd.name);
    }
}

/// Is `fname` a collected `@context.extend` declaration (valid or not)?
pub fn hasContextExtension(self: *Lowering, fname: []const u8) bool {
    for (self.program_index.context_extensions) |e| {
        if (std.mem.eql(u8, e.name, fname)) return true;
    }
    return false;
}

fn gatherEntries(
    self: *Lowering,
    decls: []const *const Node,
    entries: *std.ArrayList(ContextFieldDecl),
    seen_nodes: *std.AutoHashMap(*const Node, void),
    namespaces: *ast.DeclLists,
) void {
    for (decls) |decl| {
        switch (decl.data) {
            .context_extend_decl => |ce| {
                const gop = seen_nodes.getOrPut(decl) catch continue;
                if (gop.found_existing) continue;
                entries.append(self.alloc, .{
                    .name = ce.name,
                    .name_span = ce.name_span,
                    .type_expr = ce.type_expr,
                    .default_expr = ce.default_expr,
                    .span = decl.span,
                    .module_path = decl.source_file orelse self.main_file orelse "",
                }) catch {};
            },
            // A namespaced import wraps its module's decls inline — descend so
            // `ns :: @import "m"` still contributes m's context fields —
            // imports gate existence, never visibility.
            .namespace_decl => |ns| if (namespaces.enter(ns.decls)) gatherEntries(self, ns.decls, entries, seen_nodes, namespaces),
            .scope_decl => |scope| if (namespaces.enter(scope.decls)) gatherEntries(self, scope.decls, entries, seen_nodes, namespaces),
            else => {},
        }
    }
}

fn entryLessThan(_: void, a: ContextFieldDecl, b: ContextFieldDecl) bool {
    return switch (std.mem.order(u8, a.module_path, b.module_path)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.order(u8, a.name, b.name) == .lt,
    };
}

/// Rewrite an already-appended diagnostic's source file. `addFmtId` stamps the
/// ambient `current_source_file`; collision primaries need the entry's OWN
/// file regardless of what is ambient during the pass.
fn pinDiagnosticFile(diags: *errors.DiagnosticList, id: usize, file: []const u8) void {
    if (id < diags.items.items.len) diags.items.items[id].source_file = file;
}

const ContextStructRef = struct { node: *const Node, decl: ast.StructDecl };

/// Find the `Context :: struct {...}` declaration (same shapes as
/// `detectContextDecl`) so builtin-field collisions can name its site.
fn findContextStructDecl(alloc: std.mem.Allocator, decls: []const *const Node) ?ContextStructRef {
    var namespaces = ast.DeclLists.init(alloc);
    defer namespaces.deinit();
    return findContextStructDeclIn(decls, &namespaces);
}

fn findContextStructDeclIn(decls: []const *const Node, namespaces: *ast.DeclLists) ?ContextStructRef {
    for (decls) |decl| {
        switch (decl.data) {
            .struct_decl => |sd| if (std.mem.eql(u8, sd.name, "Context")) return .{ .node = decl, .decl = sd },
            .const_decl => |cd| if (std.mem.eql(u8, cd.name, "Context") and cd.value.data == .struct_decl)
                return .{ .node = decl, .decl = cd.value.data.struct_decl },
            .namespace_decl => |ns| if (namespaces.enter(ns.decls)) {
                if (findContextStructDeclIn(ns.decls, namespaces)) |found| return found;
            },
            .scope_decl => |scope| if (namespaces.enter(scope.decls)) {
                if (findContextStructDeclIn(scope.decls, namespaces)) |found| return found;
            },
            else => {},
        }
    }
    return null;
}
