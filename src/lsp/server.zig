const std = @import("std");
const sx = struct {
    pub const ast = @import("../ast.zig");
    pub const parser = @import("../parser.zig");
    pub const token = @import("sxlex").token;
    pub const types = @import("../types.zig");
    pub const sema = @import("../sema.zig");
    pub const errors = @import("../errors.zig");
    pub const imports = @import("../imports.zig");
    pub const c_import = @import("../c_import.zig");
    pub const core = @import("../core.zig");
    pub const print = @import("../print.zig");
};
const lsp = @import("types.zig");
const contracts = @import("../contracts.zig");
const cpu_features = @import("../cpu_features.zig");
const doc_mod = @import("document.zig");
const DocumentStore = doc_mod.DocumentStore;
const Document = doc_mod.Document;
const Transport = @import("transport.zig").Transport;
const SemaResult = sx.sema.SemaResult;

pub const Server = struct {
    /// Reset after every message: nothing allocated from it outlives the
    /// message that allocated it.
    allocator: std.mem.Allocator,
    documents: DocumentStore,
    transport: *Transport,
    io: std.Io,
    shutdown_requested: bool = false,
    root_path: []const u8 = "",
    stdlib_paths: []const []const u8 = &.{},
    /// URIs the last whole-program check published diagnostics to, so the next
    /// check can clear (publish empty for) files whose errors are now gone.
    project_diag_uris: std.StringHashMap(void),
    /// Owns `project_diag_uris` once a check has run.
    project_diag_arena: ?*doc_mod.SharedArena = null,

    pub fn init(session: std.mem.Allocator, message: std.mem.Allocator, transport: *Transport, io: std.Io, stdlib_paths: []const []const u8) Server {
        return .{
            .allocator = message,
            .documents = DocumentStore.init(session, io, stdlib_paths, std.heap.page_allocator),
            .transport = transport,
            .io = io,
            .stdlib_paths = stdlib_paths,
            .project_diag_uris = std.StringHashMap(void).init(session),
        };
    }

    pub fn handleMessage(self: *Server, raw: []const u8) bool {
        defer self.documents.reclaim();
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch {
            return true;
        };
        const root = parsed.value;

        const method = jsonStr(jsonGet(root, "method") orelse return true) orelse return true;

        const id = jsonGet(root, "id");
        const params = jsonGet(root, "params");

        if (std.mem.eql(u8, method, "initialize")) {
            self.handleInitialize(id, params) catch |e| self.logError(method, e);
        } else if (std.mem.eql(u8, method, "initialized")) {
            // Nothing to do
        } else if (std.mem.eql(u8, method, "shutdown")) {
            self.shutdown_requested = true;
            if (id) |req_id| {
                const id_json = lsp.valueToJson(self.allocator, req_id) catch return true;
                const resp = lsp.jsonRpcResponse(self.allocator, id_json, "null") catch return true;
                self.transport.writeMessage(resp) catch {};
            }
        } else if (std.mem.eql(u8, method, "exit")) {
            return false;
        } else if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            if (params) |p| self.handleDidOpen(p) catch |e| self.logError(method, e);
        } else if (std.mem.eql(u8, method, "textDocument/didChange")) {
            if (params) |p| self.handleDidChange(p) catch |e| self.logError(method, e);
        } else if (std.mem.eql(u8, method, "textDocument/didClose")) {
            if (params) |p| self.handleDidClose(p);
        } else if (std.mem.eql(u8, method, "textDocument/didSave")) {
            self.runProjectCheck();
        } else if (std.mem.eql(u8, method, "textDocument/definition")) {
            if (params) |p| self.handleDefinition(id, p) catch |e| self.logError(method, e);
        } else if (std.mem.eql(u8, method, "textDocument/references")) {
            if (params) |p| self.handleReferences(id, p) catch |e| self.logError(method, e);
        } else if (std.mem.eql(u8, method, "textDocument/hover")) {
            if (params) |p| self.handleHover(id, p) catch |e| self.logError(method, e);
        } else if (std.mem.eql(u8, method, "textDocument/documentSymbol")) {
            if (params) |p| self.handleDocumentSymbol(id, p) catch |e| self.logError(method, e);
        } else if (std.mem.eql(u8, method, "textDocument/completion")) {
            if (params) |p| self.handleCompletion(id, p) catch |e| self.logError(method, e);
        } else if (std.mem.eql(u8, method, "textDocument/signatureHelp")) {
            if (params) |p| self.handleSignatureHelp(id, p) catch |e| self.logError(method, e);
        } else if (std.mem.eql(u8, method, "textDocument/semanticTokens/full")) {
            if (params) |p| self.handleSemanticTokens(id, p) catch |e| self.logError(method, e);
        } else if (std.mem.eql(u8, method, "textDocument/inlayHint")) {
            if (params) |p| self.handleInlayHint(id, p) catch |e| self.logError(method, e);
        }

        return true;
    }

    fn logError(self: *Server, method: []const u8, err: anyerror) void {
        self.logMessage("lsp: {s} failed: {s}", .{ method, @errorName(err) });
    }

    fn logMessage(self: *Server, comptime fmt: []const u8, args: anytype) void {
        const stderr = std.Io.File.stderr();
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
        stderr.writeStreamingAll(self.io, msg) catch {};
    }

    const RequestContext = struct {
        id_json: []const u8,
        uri: []const u8,
    };

    fn extractRequest(self: *Server, id: ?std.json.Value, params: std.json.Value) !?RequestContext {
        const req_id = id orelse return null;
        const id_json = try lsp.valueToJson(self.allocator, req_id);
        const td = jsonGet(params, "textDocument") orelse return null;
        const uri = jsonStr(jsonGet(td, "uri") orelse return null) orelse return null;
        return .{ .id_json = id_json, .uri = uri };
    }

    fn extractPosition(params: std.json.Value) ?struct { line: u32, character: u32 } {
        const position = jsonGet(params, "position") orelse return null;
        const line = std.math.cast(u32, jsonInt(jsonGet(position, "line") orelse return null) orelse return null) orelse return null;
        const character = std.math.cast(u32, jsonInt(jsonGet(position, "character") orelse return null) orelse return null) orelse return null;
        return .{ .line = line, .character = character };
    }

    fn sendResponse(self: *Server, id_json: []const u8, result_json: []const u8) !void {
        const resp = try lsp.jsonRpcResponse(self.allocator, id_json, result_json);
        try self.transport.writeMessage(resp);
    }

    fn handleInitialize(self: *Server, id: ?std.json.Value, params: ?std.json.Value) !void {
        // chdir to workspace root so relative paths in @import c work
        chdir: {
            const p = params orelse break :chdir;
            const root_uri_val = jsonGet(p, "rootUri") orelse break :chdir;
            const root_uri = jsonStr(root_uri_val) orelse break :chdir;
            const prefix = "file://";
            if (!std.mem.startsWith(u8, root_uri, prefix)) break :chdir;
            const root_path = root_uri[prefix.len..];
            self.root_path = self.documents.allocator.dupe(u8, root_path) catch break :chdir;
            self.documents.root_path = self.root_path;
            const path_z = self.allocator.dupeZ(u8, root_path) catch break :chdir;
            sx.imports.enterDirectory(path_z);
        }
        const req_id = id orelse return;
        const id_json = try lsp.valueToJson(self.allocator, req_id);
        const result_json = try lsp.initializeResultJson(self.allocator);
        try self.sendResponse(id_json, result_json);
    }

    // ---- Document lifecycle ----

    fn handleDidOpen(self: *Server, params: std.json.Value) !void {
        const td = jsonGet(params, "textDocument") orelse return;
        const uri = jsonStr(jsonGet(td, "uri") orelse return) orelse return;
        const text = jsonStr(jsonGet(td, "text") orelse return) orelse return;
        const version = jsonInt(jsonGet(td, "version") orelse return) orelse return;

        try self.refreshEditorIndex(uri, text, version);
        self.runProjectCheck();
    }

    fn handleDidChange(self: *Server, params: std.json.Value) !void {
        const td = jsonGet(params, "textDocument") orelse return;
        const uri = jsonStr(jsonGet(td, "uri") orelse return) orelse return;
        const version = jsonInt(jsonGet(td, "version") orelse return) orelse return;

        const changes_arr = jsonArr(jsonGet(params, "contentChanges") orelse return) orelse return;
        if (changes_arr.len == 0) return;

        const last = changes_arr[changes_arr.len - 1];
        const text = jsonStr(jsonGet(last, "text") orelse return) orelse return;

        try self.refreshEditorIndex(uri, text, version);
    }

    fn handleDidClose(_: *Server, params: std.json.Value) void {
        _ = params;
        // Documents stay in the store (imports may reference them).
    }

    // ---- Go to definition ----

    fn appendRefLoc(self: *Server, buf: *std.ArrayList(u8), first: *bool, target_doc: *const Document, span: sx.ast.Span) !void {
        if (!first.*) try buf.append(self.allocator, ',');
        first.* = false;
        const uri = try self.fileUri(target_doc.path);
        const range = spanToRange(target_doc.source, span);
        const loc = try lsp.locationJson(self.allocator, uri, range);
        try buf.appendSlice(self.allocator, loc);
    }

    /// textDocument/references — all uses of the symbol under the cursor (a
    /// reference or a definition). Same-file matches are precise (by symbol
    /// index); cross-file matches a top-level name (functions/types/globals).
    fn handleReferences(self: *Server, id: ?std.json.Value, params: std.json.Value) !void {
        const ctx = try self.extractRequest(id, params) orelse return;
        const pos = extractPosition(params) orelse return;
        const id_json = ctx.id_json;
        const file_path = uriToFilePath(ctx.uri) orelse "";
        const doc = self.documents.get(file_path) orelse return try self.sendResponse(id_json, "null");
        const sema = doc.sema orelse doc.last_good_sema orelse return try self.sendResponse(id_json, "null");
        const offset = positionToOffset(doc.source, pos.line, pos.character) orelse return try self.sendResponse(id_json, "null");

        // References span the whole project — pull in workspace files the
        // editor hasn't opened so their uses are searched too.
        self.documents.loadWorkspaceFiles();

        var include_decl = true;
        if (jsonGet(params, "context")) |c| {
            if (jsonGet(c, "includeDeclaration")) |v| {
                if (v == .bool) include_decl = v.bool;
            }
        }

        const payload = try self.referencesPayload(doc, &sema, offset, include_decl);
        try self.sendResponse(id_json, payload);
    }

    /// Compute the `textDocument/references` JSON payload for the symbol at
    /// `offset`. Pure over the loaded documents (no transport / io), so it is
    /// unit-testable: build a `DocumentStore` of in-memory docs and call this.
    fn referencesPayload(self: *Server, doc: *const Document, sema: *const SemaResult, offset: u32, include_decl: bool) ![]const u8 {
        // A struct field / method / enum variant under the cursor — matched by
        // (owner type, name) across loaded documents.
        for (sema.member_refs) |mt| {
            if (offset < mt.span.start or offset >= mt.span.end) continue;
            var buf = std.ArrayList(u8).empty;
            try buf.append(self.allocator, '[');
            var first = true;
            var dit = self.documents.by_path.iterator();
            while (dit.next()) |entry| {
                const odoc = entry.value_ptr.*;
                const osema = odoc.sema orelse continue;
                for (osema.member_refs) |mr| {
                    if (!std.mem.eql(u8, mr.name, mt.name)) continue;
                    if (mt.declaration) |declaration| {
                        if (!std.meta.eql(mr.declaration, @as(?sx.sema.Declaration, declaration))) continue;
                    } else if (mr.owner.len != 0 and mt.owner.len != 0 and !std.mem.eql(u8, mr.owner, mt.owner)) continue;
                    if (mr.is_def and !include_decl) continue;
                    try self.appendRefLoc(&buf, &first, odoc, mr.span);
                }
            }
            try buf.append(self.allocator, ']');
            return buf.items;
        }

        // Resolve the target symbol: a reference at the cursor, or a definition.
        var target_idx: ?u32 = null;
        if (sx.sema.findReferenceAtOffset(sema.references, offset)) |ri| {
            target_idx = sema.references[ri].symbol_index;
        } else if (findSymbolNameAtOffset(sema.symbols, doc.source, offset)) |si| {
            target_idx = @intCast(si);
        }
        if (target_idx == null) return "[]";
        const target = sema.symbols[target_idx.?];
        const cross_file = target.scope_depth == 0; // only top-level names span files

        var buf = std.ArrayList(u8).empty;
        try buf.append(self.allocator, '[');
        var first = true;

        // Current document — precise by symbol index.
        if (include_decl) try self.appendRefLoc(&buf, &first, doc, target.def_span);
        for (sema.references) |ref| {
            if (ref.symbol_index == target_idx.?) try self.appendRefLoc(&buf, &first, doc, ref.span);
        }

        if (cross_file) {
            var it = self.documents.by_path.iterator();
            while (it.next()) |entry| {
                const odoc = entry.value_ptr.*;
                if (std.mem.eql(u8, odoc.path, doc.path)) continue;
                const osema = odoc.sema orelse continue;
                if (include_decl) {
                    for (osema.symbols) |sym| {
                        if (sym.scope_depth == 0 and sym.origin == null and sameDeclaration(sym, target)) {
                            try self.appendRefLoc(&buf, &first, odoc, sym.def_span);
                        }
                    }
                }
                for (osema.references) |ref| {
                    const rs = osema.symbols[ref.symbol_index];
                    if (rs.scope_depth == 0 and sameDeclaration(rs, target)) {
                        try self.appendRefLoc(&buf, &first, odoc, ref.span);
                    }
                }
            }
        }

        try buf.append(self.allocator, ']');
        return buf.items;
    }

    fn sameDeclaration(a: sx.sema.Symbol, b: sx.sema.Symbol) bool {
        const left = a.declaration orelse return false;
        const right = b.declaration orelse return false;
        return std.meta.eql(left, right);
    }

    /// The name-token span of a member declaration (struct field, method, enum
    /// variant) at `offset`, or null when `offset` isn't on a declaration. Lets
    /// go-to-definition on a definition resolve to itself.
    fn selfMemberDefAt(sema: *const SemaResult, offset: u32) ?sx.ast.Span {
        for (sema.member_refs) |mr| {
            if (!mr.is_def) continue;
            if (offset < mr.span.start or offset >= mr.span.end) continue;
            return mr.span;
        }
        return null;
    }

    fn handleDefinition(self: *Server, id: ?std.json.Value, params: std.json.Value) !void {
        const ctx = try self.extractRequest(id, params) orelse return;
        const pos = extractPosition(params) orelse return;
        const id_json = ctx.id_json;
        const uri = ctx.uri;
        const file_path = uriToFilePath(uri) orelse "";

        const doc = self.documents.get(file_path) orelse {
            return try self.sendResponse(id_json, "null");
        };
        const sema = doc.sema orelse doc.last_good_sema orelse {
            return try self.sendResponse(id_json, "null");
        };

        const offset = positionToOffset(doc.source, pos.line, pos.character) orelse {
            return try self.sendResponse(id_json, "null");
        };

        // 0. Cursor sits on a member's own declaration (struct field, method
        // name, enum variant). Go-to-definition resolves to itself so the
        // editor recognises it as a definition — clicking a definition then
        // surfaces references instead of doing nothing.
        if (selfMemberDefAt(&sema, offset)) |def_span| {
            const self_uri = try self.fileUri(doc.path);
            const loc = try lsp.locationJson(self.allocator, self_uri, spanToRange(doc.source, def_span));
            const arr = try std.fmt.allocPrint(self.allocator, "[{s}]", .{loc});
            return try self.sendResponse(id_json, arr);
        }

        // 0b. Member USE at offset — the (owner, name) index sema recorded at
        // the use site: `recv.method`/`recv.field` accesses, struct-literal
        // and push-literal field names. The owner was inferred in scope at
        // analysis time, so this beats the name-heuristic in step 1 (which
        // resolves a variable receiver by LAST symbol of that name file-wide
        // and can land on a different function's same-named local).
        if (memberUseAt(&sema, offset)) |mr| {
            if (mr.owner.len != 0) {
                if (std.mem.eql(u8, mr.owner, "Context")) {
                    if (try self.sendContextFieldDef(id_json, doc, mr.name, mr.span)) return;
                } else if (findMemberDefAcrossDocs(&self.documents, mr.owner, mr.name, mr.declaration)) |def| {
                    if (try self.sendSpanLocation(id_json, def.doc, def.span, doc, mr.span)) return;
                }
            }
        }

        if (sx.sema.findReferenceAtOffset(sema.references, offset)) |ref_idx| {
            const ref = sema.references[ref_idx];
            if (ref.symbol_index < sema.symbols.len) {
                const sym = sema.symbols[ref.symbol_index];
                if (try self.sendSymbolLocationWithOrigin(id_json, doc, sym, ref.span)) return;
            }
        }

        // 1. Qualified name (e.g. "std.print" or UFCS "list.append") — only
        // when the cursor is ON the member part; the origin span is just the
        // member, so the editor underlines `init`, not `BitWriter.init`. On
        // the receiver part the identifier steps below resolve the receiver.
        if (extractQualifiedName(doc.source, offset)) |qn| qualified: {
            const qn_origin = qualifiedMemberOrigin(qn, offset) orelse break :qualified;
            // `context.field` — the implicit context (not a declared symbol;
            // a user binding named `context` shadows it): resolve against the
            // program's assembled Context (extension declarations
            // program-wide, builtin fields in core.sx).
            if (std.mem.eql(u8, qn.ns, "context") and findSymbolByName(sema.symbols, "context") == null) {
                if (try self.sendContextFieldDef(id_json, doc, qn.member, qn_origin)) return;
            }
            const qualified = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ qn.ns, qn.member });
            if (sema.selection.select(qualified)) |decl| {
                if (try self.sendDeclarationLocation(id_json, doc, decl, qn_origin)) return;
            }

            // Struct method/field: obj.method or Type.method or obj.field.
            // Before the UFCS guess — a member on the receiver's own type
            // wins over a same-named free function (language resolution order).
            if (try self.resolveStructMemberDef(id_json, sema, doc, qn.ns, qn.member, qn_origin)) return;

            // UFCS: obj.method → find free function "method"
            if (findSymbolByName(sema.symbols, qn.member)) |si| {
                const sym = sema.symbols[si];
                if (sym.kind == .function) {
                    if (try self.sendSymbolLocationWithOrigin(id_json, doc, sym, qn_origin)) return;
                }
            }
        }

        // 1b. Dot-shorthand: .method(args) — identifier preceded by dot with no qualifier
        if (extractIdentAtOffset(doc.source, offset)) |name| {
            const name_start = @as(u32, @intCast(@intFromPtr(name.ptr) - @intFromPtr(doc.source.ptr)));
            if (name_start > 0 and doc.source[name_start - 1] == '.' and
                (name_start < 2 or !isIdentChar(doc.source[name_start - 2])))
            {
                const name_end = name_start + @as(u32, @intCast(name.len));
                const origin = sx.ast.Span{ .start = name_start, .end = name_end };
                // Search all type declarations for a matching method/variant/field
                for (sema.symbols) |sym| {
                    if (sym.kind != .struct_type and sym.kind != .enum_type) continue;
                    const lookup = self.findSelectedDecl(sema, doc, sym.name) orelse continue;
                    if (try self.sendMemberLocation(id_json, lookup, name, doc, origin)) return;
                }
            }
        }

        // 3. Symbol definition name at offset
        if (findSymbolNameAtOffset(sema.symbols, doc.source, offset)) |sym_idx| {
            const sym = sema.symbols[sym_idx];
            if (try self.sendSymbolLocationWithOrigin(id_json, doc, sym, sym.def_span)) return;
        }

        // 4. @import "path" string → open the file (or directory)
        if (findImportPathAtOffset(doc.source, offset)) |import_path| {
            const base_dir = sx.imports.dirName(file_path);
            const rp: ?[]const u8 = if (self.root_path.len > 0) self.root_path else null;
            var paths = sx.imports.ImportPaths.init(self.allocator, rp, self.stdlib_paths);
            const target = try paths.resolve(base_dir, import_path);

            // A directory has no single file to navigate to.
            if (target.kind == .file) {
                const target_uri = try self.fileUri(target.path);
                const range = lsp.Range{
                    .start = .{ .line = 0, .character = 0 },
                    .end = .{ .line = 0, .character = 0 },
                };
                const loc_json = try lsp.locationJson(self.allocator, target_uri, range);
                try self.sendResponse(id_json, loc_json);
                return;
            }
        }

        // 5. Fallback: identifier in string interpolation
        if (extractIdentAtOffset(doc.source, offset)) |name| {
            const name_start = @as(u32, @intCast(@intFromPtr(name.ptr) - @intFromPtr(doc.source.ptr)));
            const is_qualified = name_start > 0 and doc.source[name_start - 1] == '.';
            if (!is_qualified) {
                if (findSymbolByName(sema.symbols, name)) |si| {
                    const sym = sema.symbols[si];
                    const name_end = name_start + @as(u32, @intCast(name.len));
                    const origin = sx.ast.Span{ .start = name_start, .end = name_end };
                    if (try self.sendSymbolLocationWithOrigin(id_json, doc, sym, origin)) return;
                }
            }
        }

        try self.sendResponse(id_json, "null");
    }

    // ---- Hover ----

    fn handleHover(self: *Server, id: ?std.json.Value, params: std.json.Value) !void {
        const ctx = try self.extractRequest(id, params) orelse return;
        const pos = extractPosition(params) orelse return;
        const id_json = ctx.id_json;
        const file_path = uriToFilePath(ctx.uri) orelse "";

        const doc = self.documents.get(file_path) orelse {
            return try self.sendResponse(id_json, "null");
        };
        const sema = doc.sema orelse {
            return try self.sendResponse(id_json, "null");
        };
        const root = doc.root orelse {
            return try self.sendResponse(id_json, "null");
        };

        const offset = positionToOffset(doc.source, pos.line, pos.character) orelse {
            return try self.sendResponse(id_json, "null");
        };

        // Qualified name (e.g. std.print)
        if (extractQualifiedName(doc.source, offset)) |qn| {
            // `context.field` — Context field hover (declaration spelling +
            // declaring module for an extension; struct-field hover builtin).
            // Only when the cursor is on the FIELD part — on the `context`
            // part the bare-identifier branch below shows the whole
            // assembled Context instead.
            if (std.mem.eql(u8, qn.ns, "context") and findSymbolByName(sema.symbols, "context") == null and
                offset >= qn.full_end - @as(u32, @intCast(qn.member.len)))
            {
                if (try self.formatContextFieldHover(doc, qn.member)) |hover_text| {
                    const hover_json = try lsp.hoverJson(self.allocator, hover_text);
                    return try self.sendResponse(id_json, hover_json);
                }
            }
            var path_start = qn.full_start;
            while (path_start > 0 and (isIdentChar(doc.source[path_start - 1]) or doc.source[path_start - 1] == '.')) path_start -= 1;
            if (self.findSelectedDecl(sema, doc, doc.source[path_start..qn.full_end])) |selected| {
                const hover_text = try formatDeclHover(self.allocator, selected.node, selected.doc);
                const hover_json = try lsp.hoverJson(self.allocator, hover_text);
                return try self.sendResponse(id_json, hover_json);
            }
            // Struct field hover (e.g. point.x)
            if (try self.formatStructFieldHover(doc, qn.ns, qn.member)) |hover_text| {
                const hover_json = try lsp.hoverJson(self.allocator, hover_text);
                return try self.sendResponse(id_json, hover_json);
            }
        }

        // Struct-literal / push-literal field name hover (a member USE with a
        // resolved owner — `push .{ ui = … }` hovers the Context field).
        if (memberUseAt(&sema, offset)) |mr| {
            if (mr.owner.len != 0) {
                const hover_text = if (mr.instance) |instance|
                    try self.formatInstanceFieldHover(instance, mr.name)
                else if (std.mem.eql(u8, mr.owner, "Context"))
                    try self.formatContextFieldHover(doc, mr.name)
                else
                    try self.formatStructFieldHover(doc, mr.owner, mr.name);
                if (hover_text) |txt| {
                    const hover_json = try lsp.hoverJson(self.allocator, txt);
                    return try self.sendResponse(id_json, hover_json);
                }
            }
        }

        // Bare `context` identifier — the whole assembled Context in one
        // hover (builtin prefix + every `@context.extend` field, each with
        // its declaring module).
        if (extractIdentAtOffset(doc.source, offset)) |name| {
            if (std.mem.eql(u8, name, "context") and findSymbolByName(sema.symbols, "context") == null) {
                if (try self.formatContextHover(sema, doc)) |hover_text| {
                    const hover_json = try lsp.hoverJson(self.allocator, hover_text);
                    return try self.sendResponse(id_json, hover_json);
                }
            }
        }

        // Enum variant hover
        if (sx.sema.findNodeAtOffset(root, offset)) |node| {
            if (node.data == .enum_literal) {
                if (try self.formatEnumVariantHover(doc, node.data.enum_literal.name)) |hover_text| {
                    const hover_json = try lsp.hoverJson(self.allocator, hover_text);
                    return try self.sendResponse(id_json, hover_json);
                }
            }
        }

        // Find symbol via reference or definition name
        var sym_idx: ?usize = null;
        if (sx.sema.findReferenceAtOffset(sema.references, offset)) |ref_idx| {
            const si = sema.references[ref_idx].symbol_index;
            if (si < sema.symbols.len) sym_idx = si;
        } else {
            sym_idx = findSymbolNameAtOffset(sema.symbols, doc.source, offset);
        }

        // Fallback: identifier in string interpolation
        if (sym_idx == null) {
            if (extractIdentAtOffset(doc.source, offset)) |name| {
                const name_start = @as(u32, @intCast(@intFromPtr(name.ptr) - @intFromPtr(doc.source.ptr)));
                const is_qualified = name_start > 0 and doc.source[name_start - 1] == '.';
                if (!is_qualified) {
                    sym_idx = findSymbolByName(sema.symbols, name);
                }
            }
        }

        if (sym_idx) |si| {
            const sym = sema.symbols[si];
            const hover_doc = self.resolveSymbolDoc(doc, sym);
            const hover_text = try formatSymbolHover(self.allocator, sym, hover_doc);
            const hover_json = try lsp.hoverJson(self.allocator, hover_text);
            return try self.sendResponse(id_json, hover_json);
        }

        try self.sendResponse(id_json, "null");
    }

    // ---- Document symbols ----

    fn handleDocumentSymbol(self: *Server, id: ?std.json.Value, params: std.json.Value) !void {
        const ctx = try self.extractRequest(id, params) orelse return;
        const id_json = ctx.id_json;
        const file_path = uriToFilePath(ctx.uri) orelse "";

        const doc = self.documents.get(file_path) orelse {
            return try self.sendResponse(id_json, "[]");
        };
        const sema = doc.sema orelse {
            return try self.sendResponse(id_json, "[]");
        };

        var doc_symbols = std.ArrayList(lsp.DocumentSymbol).empty;
        for (sema.symbols) |sym| {
            if (sym.scope_depth != 0) continue;
            // Only show symbols defined in this file
            if (sym.origin != null) continue;

            const kind: u32 = switch (sym.kind) {
                .function => @intFromEnum(lsp.SymbolKindLsp.Function),
                .variable => @intFromEnum(lsp.SymbolKindLsp.Variable),
                .constant => @intFromEnum(lsp.SymbolKindLsp.Constant),
                .enum_type => @intFromEnum(lsp.SymbolKindLsp.Enum),
                .struct_type => @intFromEnum(lsp.SymbolKindLsp.Struct),
                .constraint_type, .interface_type => @intFromEnum(lsp.SymbolKindLsp.Interface),
                .type_alias => @intFromEnum(lsp.SymbolKindLsp.Class),
                .param => @intFromEnum(lsp.SymbolKindLsp.Variable),
                .namespace => @intFromEnum(lsp.SymbolKindLsp.Namespace),
            };

            const range = spanToRange(doc.source, sym.def_span);
            try doc_symbols.append(self.allocator, .{
                .name = sym.name,
                .kind = kind,
                .range = range,
                .selection_range = range,
            });
        }

        const symbols_json = try lsp.documentSymbolsJson(self.allocator, doc_symbols.items);
        try self.sendResponse(id_json, symbols_json);
    }

    // ---- Completion ----

    fn handleCompletion(self: *Server, id: ?std.json.Value, params: std.json.Value) !void {
        const ctx = try self.extractRequest(id, params) orelse return;
        const pos = extractPosition(params) orelse return;
        const id_json = ctx.id_json;
        const file_path = uriToFilePath(ctx.uri) orelse "";

        const doc = self.documents.get(file_path) orelse {
            return try self.sendResponse(id_json, "[]");
        };

        // Check if cursor is after a dot
        if (positionToOffset(doc.source, pos.line, pos.character)) |off| {
            var scan = off;
            while (scan > 0 and isIdentChar(doc.source[scan - 1])) scan -= 1;
            if (scan > 0 and doc.source[scan - 1] == '.') {
                try self.handleDotCompletion(id_json, doc, scan);
                return;
            }
        }

        // Regular completion: all in-scope symbols + keywords
        // Fall back to last successful analysis when current parse/analysis fails
        // (common while user is mid-typing)
        const sema = doc.sema orelse doc.last_good_sema orelse {
            return try self.sendResponse(id_json, "[]");
        };

        var items = std.ArrayList(lsp.CompletionItem).empty;

        // Inside a `push .{ … }` literal the field-name position patches
        // Context fields — offer the assembled field set first (clients rank
        // these above the general symbols below).
        if (positionToOffset(doc.source, pos.line, pos.character)) |off| {
            if (insidePushLiteral(doc.source, off)) {
                try self.appendContextFieldCompletions(&items, sema, doc);
            }
        }

        for (sema.symbols) |sym| {
            const kind: u32 = switch (sym.kind) {
                .function => @intFromEnum(lsp.CompletionItemKind.Function),
                .variable => @intFromEnum(lsp.CompletionItemKind.Variable),
                .constant => @intFromEnum(lsp.CompletionItemKind.Constant),
                .enum_type => @intFromEnum(lsp.CompletionItemKind.Enum),
                .struct_type => @intFromEnum(lsp.CompletionItemKind.Struct),
                .constraint_type, .interface_type => @intFromEnum(lsp.CompletionItemKind.Interface),
                .type_alias => @intFromEnum(lsp.CompletionItemKind.Class),
                .param => @intFromEnum(lsp.CompletionItemKind.Variable),
                .namespace => @intFromEnum(lsp.CompletionItemKind.Module),
            };

            const detail = if (sym.ty) |ty| try ty.displayName(self.allocator) else null;

            try items.append(self.allocator, .{
                .label = sym.name,
                .kind = kind,
                .detail = detail,
            });
        }

        // `constraint` and `interface` are contextual — heads in the `::`-head
        // slot, ordinary identifiers elsewhere — but a completion list has no
        // slot to condition on, so they are offered like any other head word.
        const keywords = [_][]const u8{
            "if",         "else",      "then",  "return", "defer",
            "match",      "case",      "break", "enum",   "struct",
            "true",       "false",     "xx",    "while",  "continue",
            "and",        "or",        "union", "is",     "impl",
            "constraint", "interface", "as",
        };

        const builtins = [_]struct { label: []const u8, detail: []const u8 }{
            .{ .label = "@typeOf", .detail = "(val: $T) -> Type" },
            .{ .label = "@typeName", .detail = "(T | tp: Type) -> string" },
            .{ .label = "@typeInfo", .detail = "(T | tp: Type) -> TypeInfo — kind-first reflection" },
            .{ .label = "@typeEq", .detail = "(A: Type, B: Type) -> bool" },
            .{ .label = "@isFlags", .detail = "(T | tp: Type) -> bool" },
            .{ .label = "@pointeeType", .detail = "($P: Type) -> Type — *X -> X" },
            .{ .label = "@anyElement", .detail = "(elem: Type, av: any, idx: i64) -> any — array/vector element view" },
            .{ .label = "@rawAnyData", .detail = "(av: any) -> *void — the view's data pointer" },
            .{ .label = "@rawMakeAny", .detail = "(tp: Type, data: *void) -> any — assemble a view (unchecked)" },
            .{ .label = "@errorName", .detail = "(e: $T) -> string" },
            .{ .label = "@errorPayload", .detail = "(e: $T) -> any" },
            .{ .label = "@len", .detail = "(v: any) -> i64 — the boxed value's part count" },
            .{ .label = "@field", .detail = "(v, idx: i64) — typed struct field at a compile-time index; otherwise any view" },
            .{ .label = "@inner", .detail = "(v: any) -> ?any — the optional's payload view" },
            .{ .label = "@unbox", .detail = "($T: Type, v: any) -> T — unchecked typed read" },
            .{ .label = "@tag", .detail = "(v: $T) -> $R — an enum value's tag" },
            .{ .label = "@convert", .detail = "($T: Type, v: $S/Into(T), alloc: Allocator = context.allocator) -> T — the impl Into(T) for S conversion" },
            .{ .label = "@reinterpret", .detail = "($T: Type, v: $S) -> T — v's bytes read as a T of the same size" },
            .{ .label = "@This", .detail = "() -> Type — the enclosing struct, union, enum or member" },
            .{ .label = "@sizeOf", .detail = "(T | tp: Type) -> i64" },
            .{ .label = "@alignOf", .detail = "(T | tp: Type) -> i64" },
            .{ .label = "@trap", .detail = "() -> noreturn — stop the program with a trap instruction" },
            .{ .label = "@memcpy", .detail = "(dst: *void, src: *void, len: $T) -> void — copy len bytes, the ranges do not overlap" },
            .{ .label = "@memmove", .detail = "(dst: *void, src: *void, len: $T) -> void — copy len bytes, the ranges may overlap" },
            .{ .label = "@memset", .detail = "(dst: *void, val: u8, len: $T) -> void — write val to len bytes" },
            .{ .label = "@memcmp", .detail = "(a: *void, b: *void, len: $T) -> i32 — compare len bytes" },
            .{ .label = "@abi", .detail = "(.c | .win64 | .naked) — the calling convention of a function or a function type" },
            .{ .label = "@extern", .detail = "(LIB, \"sym\") — import a symbol; each argument is optional" },
            .{ .label = "@export", .detail = "(\"sym\") — define and expose a symbol; the argument is optional" },
            .{ .label = "@align", .detail = "(N) — align a typed binding or a function to N bytes, a power of two" },
            .{ .label = "@section", .detail = "(\".name\") — place a module-scope binding or a function in a section" },
        };
        for (&keywords) |kw| {
            try items.append(self.allocator, .{
                .label = kw,
                .kind = @intFromEnum(lsp.CompletionItemKind.Keyword),
            });
        }
        for (&builtins) |b| {
            try items.append(self.allocator, .{
                .label = b.label,
                .kind = @intFromEnum(lsp.CompletionItemKind.Function),
                .detail = b.detail,
            });
        }

        const items_json = try lsp.completionItemsJson(self.allocator, items.items);
        try self.sendResponse(id_json, items_json);
    }

    fn handleDotCompletion(self: *Server, id_json: []const u8, doc: *const Document, cursor_offset: u32) !void {
        var items = std.ArrayList(lsp.CompletionItem).empty;

        if (extractDotPrefix(doc.source, cursor_offset)) |prefix| {
            if (try self.appendCompilerFactCompletions(&items, prefix)) {
                const items_json = try lsp.completionItemsJson(self.allocator, items.items);
                return try self.sendResponse(id_json, items_json);
            }
            if (doc.sema orelse doc.last_good_sema) |sema| {
                // `context.` — the assembled Context's fields: the builtin
                // prefix plus every `@context.extend` field in the workspace.
                if (std.mem.eql(u8, prefix, "context") and findSymbolByName(sema.symbols, "context") == null) {
                    try self.appendContextFieldCompletions(&items, sema, doc);
                    if (items.items.len > 0) {
                        const items_json = try lsp.completionItemsJson(self.allocator, items.items);
                        return try self.sendResponse(id_json, items_json);
                    }
                }
                if (try sema.selection.members(prefix)) |members| {
                    defer sema.selection.alloc.free(members);
                    for (members) |selected| {
                        const node = selected.declaration.info().node orelse continue;
                        try collectDeclCompletions(self.allocator, &items, &.{@constCast(node)});
                    }
                } else if (doc.root) |root| {
                    // Try as type name directly (e.g. Vec2., Color.)
                    try self.collectMemberCompletions(&items, sema, doc, prefix);

                    // Try as variable name — resolve to type and offer fields + UFCS methods
                    if (items.items.len == 0) {
                        if (resolveVariableType(sema, prefix)) |type_name| {
                            try self.collectMemberCompletions(&items, sema, doc, type_name);
                            try self.collectUfcsCompletions(&items, root, type_name);
                        }
                    }
                }
            }
            // Fallback: try resolving as a match arm capture variable (works without current parse)
            if (items.items.len == 0) {
                try self.collectCaptureCompletions(&items, doc, cursor_offset, prefix);
            }
        } else {
            // Bare dot (no prefix) — check if we're inside a match expression
            // and offer the subject's enum variants (e.g. case .quit)
            try self.collectMatchEnumCompletions(&items, doc, cursor_offset);
        }

        const items_json = try lsp.completionListJson(self.allocator, items.items);
        try self.sendResponse(id_json, items_json);
    }

    /// The members of the compiler's facts after `prefix`: the fields of
    /// `@host`, the architectures of `@host.cpu`, the features of
    /// `@host.cpu.<arch>`, and the forms of `@cpu`. False for any other prefix.
    fn appendCompilerFactCompletions(self: *Server, items: *std.ArrayList(lsp.CompletionItem), prefix: []const u8) !bool {
        if (std.mem.eql(u8, prefix, "@host")) {
            for (contracts.find("@host").?.fields) |f| {
                try items.append(self.allocator, .{ .label = f.name, .kind = @intFromEnum(lsp.CompletionItemKind.Field), .detail = f.type_name });
            }
            return true;
        }
        if (std.mem.eql(u8, prefix, "@host.cpu")) {
            for (std.enums.values(cpu_features.Arch)) |arch| {
                try items.append(self.allocator, .{ .label = @tagName(arch), .kind = @intFromEnum(lsp.CompletionItemKind.Field), .detail = "CPU features" });
            }
            return true;
        }
        if (std.mem.startsWith(u8, prefix, "@host.cpu.")) {
            const arch = std.meta.stringToEnum(cpu_features.Arch, prefix["@host.cpu.".len..]) orelse return false;
            for (cpu_features.features) |f| {
                if (f.arch != arch) continue;
                try items.append(self.allocator, .{ .label = f.sx_name, .kind = @intFromEnum(lsp.CompletionItemKind.Field), .detail = f.llvm_name });
            }
            return true;
        }
        if (std.mem.eql(u8, prefix, "@cpu")) {
            for ([_][]const u8{ "has", "require", "enable" }) |form| {
                try items.append(self.allocator, .{ .label = form, .kind = @intFromEnum(lsp.CompletionItemKind.Keyword), .detail = "@cpu" });
            }
            return true;
        }
        return false;
    }

    fn collectMatchEnumCompletions(self: *Server, items: *std.ArrayList(lsp.CompletionItem), doc: *const Document, cursor_offset: u32) !void {
        // Text-based approach: scan backward from cursor to find enclosing "match SUBJECT {"
        // This works even when the file has parse errors (user is mid-typing)
        const subject_name = findMatchSubjectText(doc.source, cursor_offset) orelse return;

        // Use sema (current or last successful) to resolve the subject's type
        const sema = doc.sema orelse doc.last_good_sema orelse return;

        // Resolve subject name to an enum type
        const enum_name = self.resolveExprEnumType(sema, subject_name) orelse return;

        // Use enum variant names directly from sema symbols (works even without doc.root)
        for (sema.symbols) |sym| {
            if (!std.mem.eql(u8, sym.name, enum_name)) continue;
            if (sym.kind != .enum_type) continue;

            // Find the enum_decl node in the origin doc (or main doc)
            const lookup_doc = if (sym.origin) |origin_path|
                self.documents.get(origin_path)
            else
                null;
            const lookup_root = if (lookup_doc) |ld| ld.root orelse doc.root else doc.root;
            const root = lookup_root orelse continue;

            if (sx.sema.findNodeAtOffset(root, sym.def_span.start)) |node| {
                if (node.data == .enum_decl) {
                    for (node.data.enum_decl.variant_names) |variant| {
                        try items.append(self.allocator, .{
                            .label = variant,
                            .kind = @intFromEnum(lsp.CompletionItemKind.EnumMember),
                        });
                    }
                }
            }
            break;
        }
    }

    /// Scan backward through source text to find the subject of an enclosing match expression.
    /// Looks for the pattern: match SUBJECT { ... case .
    /// Returns the subject text (e.g. "event", "e.key") or null.
    fn findMatchSubjectText(source: []const u8, cursor_offset: u32) ?[]const u8 {
        var pos: u32 = cursor_offset;
        var brace_depth: u32 = 0;

        // Walk backward, tracking brace depth, looking for "match SUBJECT {"
        while (pos > 2) {
            pos -= 1;
            const ch = source[pos];
            if (ch == '}') {
                brace_depth += 1;
            } else if (ch == '{') {
                if (brace_depth > 0) {
                    brace_depth -= 1;
                } else {
                    // Found an unmatched '{' — read the subject before it
                    var end = pos;
                    while (end > 0 and std.ascii.isWhitespace(source[end - 1])) end -= 1;
                    var start = end;
                    while (start > 0 and (isIdentChar(source[start - 1]) or source[start - 1] == '.')) {
                        start -= 1;
                    }
                    if (start < end) {
                        // The subject counts only when `match` heads it
                        var kw_end = start;
                        while (kw_end > 0 and std.ascii.isWhitespace(source[kw_end - 1])) kw_end -= 1;
                        if (kw_end >= 5 and std.mem.eql(u8, source[kw_end - 5 .. kw_end], "match")) {
                            return source[start..end];
                        }
                    }
                    // Not a match expr — but keep scanning (might be a nested block)
                }
            }
        }
        return null;
    }

    /// Resolve a capture variable's struct type by scanning backward for `case .VARIANT: |name|`
    /// and looking up the variant's payload type in the enum declaration.
    fn collectCaptureCompletions(self: *Server, items: *std.ArrayList(lsp.CompletionItem), doc: *const Document, cursor_offset: u32, var_name: []const u8) !void {
        const sema = doc.sema orelse doc.last_good_sema orelse return;

        // Scan backward from cursor to find: case .VARIANT: |var_name|
        const variant_name = findCaptureVariant(doc.source, cursor_offset, var_name) orelse return;

        // Find the enclosing match subject
        const subject_name = findMatchSubjectText(doc.source, cursor_offset) orelse return;

        // Resolve subject to an enum type
        const enum_name = self.resolveExprEnumType(sema, subject_name) orelse return;

        // Find the enum_decl and look up the variant's payload type
        for (sema.symbols) |sym| {
            if (!std.mem.eql(u8, sym.name, enum_name)) continue;
            if (sym.kind != .enum_type) continue;

            const lookup_doc = if (sym.origin) |origin_path|
                self.documents.get(origin_path)
            else
                null;
            const lookup_root = if (lookup_doc) |ld| ld.root orelse doc.root else doc.root;
            const root = lookup_root orelse continue;

            if (sx.sema.findNodeAtOffset(root, sym.def_span.start)) |node| {
                if (node.data == .enum_decl) {
                    const ed = node.data.enum_decl;
                    // Find the matching variant and its payload type
                    for (ed.variant_names, 0..) |vn, vi| {
                        if (!std.mem.eql(u8, vn, variant_name)) continue;
                        if (vi >= ed.variant_types.len) break;
                        const vt = ed.variant_types[vi] orelse break;
                        // The payload type should be a struct — get its name
                        const payload_type_name = if (vt.data == .type_expr) vt.data.type_expr.name else break;
                        // Now offer that struct's fields
                        const payload_sema = if (lookup_doc) |ld| ld.sema orelse sema else sema;
                        const payload_doc = if (lookup_doc) |ld| ld else doc;
                        try self.collectMemberCompletions(items, payload_sema, payload_doc, payload_type_name);
                        return;
                    }
                }
            }
            break;
        }
    }

    /// Scan backward from cursor to find `case .VARIANT: |var_name|` and return VARIANT.
    fn findCaptureVariant(source: []const u8, cursor_offset: u32, var_name: []const u8) ?[]const u8 {
        // Look backward for pattern: case .VARIANT: |var_name|
        // We search for "|var_name|" first, then look for "case .VARIANT:" before it
        var pos: u32 = cursor_offset;
        while (pos > var_name.len + 10) { // need room for "case .X: |name|"
            pos -= 1;
            // Look for the closing | of a capture
            if (source[pos] != '|') continue;
            // Check if the capture name matches
            if (pos < var_name.len + 1) continue;
            const name_end = pos;
            const name_start = pos - @as(u32, @intCast(var_name.len));
            if (!std.mem.eql(u8, source[name_start..name_end], var_name)) continue;
            // Check for the opening | before the name
            if (name_start < 1 or source[name_start - 1] != '|') continue;

            // Now scan backward from '|' to find ':' then ".VARIANT"
            var scan = name_start - 1;
            // Skip whitespace
            while (scan > 0 and std.ascii.isWhitespace(source[scan - 1])) scan -= 1;
            // Expect ':'
            if (scan < 1 or source[scan - 1] != ':') continue;
            scan -= 1;
            // Before the ':' sits the arm's enum literal (`.key_down`)
            while (scan > 0 and std.ascii.isWhitespace(source[scan - 1])) scan -= 1;
            // Extract identifier (variant name)
            const vend = scan;
            while (scan > 0 and (isIdentChar(source[scan - 1]))) scan -= 1;
            if (scan >= vend) continue;
            const variant = source[scan..vend];
            // Check for '.' before variant name
            if (scan < 1 or source[scan - 1] != '.') continue;

            return variant;
        }
        return null;
    }

    /// Resolve a text expression like "event" or "e.key" to an enum/union type name.
    fn resolveExprEnumType(self: *Server, sema: SemaResult, expr: []const u8) ?[]const u8 {
        // Simple identifier: look up variable type
        if (std.mem.indexOfScalar(u8, expr, '.') == null) {
            for (sema.symbols) |sym| {
                if (!std.mem.eql(u8, sym.name, expr)) continue;
                if (sym.kind != .variable and sym.kind != .param) continue;
                const ty = sym.ty orelse return null;
                return switch (ty) {
                    .enum_type => |n| n,
                    .union_type => |n| n,
                    else => null,
                };
            }
            return null;
        }

        // Field access: "var.field" — resolve var's struct type, then look up field
        if (std.mem.indexOfScalar(u8, expr, '.')) |dot| {
            const var_name = expr[0..dot];
            const field_name = expr[dot + 1 ..];
            for (sema.symbols) |sym| {
                if (!std.mem.eql(u8, sym.name, var_name)) continue;
                const ty = sym.ty orelse return null;
                const struct_name = switch (ty) {
                    .struct_type => |n| n,
                    .struct_instance => |i| i.name,
                    else => return null,
                };
                if (sx.sema.structTypeInfo(sema.struct_types, ty)) |info| {
                    for (info.field_names, 0..) |fname, fi| {
                        if (std.mem.eql(u8, fname, field_name) and fi < info.field_types.len) {
                            return switch (info.field_types[fi]) {
                                .enum_type => |n| n,
                                .union_type => |n| n,
                                else => null,
                            };
                        }
                    }
                }
                // Also check imported docs for struct info
                if (sym.origin) |origin_path| {
                    if (self.documents.get(origin_path)) |od| {
                        if (od.sema) |imp_sema| {
                            if (imp_sema.struct_types.get(struct_name)) |info| {
                                for (info.field_names, 0..) |fname, fi| {
                                    if (std.mem.eql(u8, fname, field_name) and fi < info.field_types.len) {
                                        return switch (info.field_types[fi]) {
                                            .enum_type => |n| n,
                                            .union_type => |n| n,
                                            else => null,
                                        };
                                    }
                                }
                            }
                        }
                    }
                }
                return null;
            }
        }

        return null;
    }

    fn collectDeclCompletions(allocator: std.mem.Allocator, items: *std.ArrayList(lsp.CompletionItem), decls: []const *sx.ast.Node) !void {
        for (decls) |decl| {
            switch (decl.data) {
                .scope_decl => |scope| try items.append(allocator, .{
                    .label = scope.name,
                    .kind = @intFromEnum(lsp.CompletionItemKind.Module),
                }),
                .import_decl => |imp| {
                    if (imp.name) |name| try items.append(allocator, .{
                        .label = name,
                        .kind = @intFromEnum(lsp.CompletionItemKind.Module),
                    });
                },
                .namespace_decl => |ns| try items.append(allocator, .{
                    .label = ns.name,
                    .kind = @intFromEnum(lsp.CompletionItemKind.Module),
                }),
                .fn_decl => |fd| {
                    var detail_buf = std.ArrayList(u8).empty;
                    try detail_buf.append(allocator, '(');
                    for (fd.params, 0..) |param, pi| {
                        if (pi > 0) try detail_buf.appendSlice(allocator, ", ");
                        try detail_buf.appendSlice(allocator, param.name);
                        if (param.type_expr.data != .inferred_type) {
                            try detail_buf.appendSlice(allocator, ": ");
                            if (param.type_expr.data == .type_expr) {
                                try detail_buf.appendSlice(allocator, param.type_expr.data.type_expr.name);
                            } else {
                                try detail_buf.appendSlice(allocator, "?");
                            }
                        }
                    }
                    try detail_buf.append(allocator, ')');
                    if (fd.return_type) |rt| {
                        try detail_buf.appendSlice(allocator, " -> ");
                        if (rt.data == .type_expr) {
                            try detail_buf.appendSlice(allocator, rt.data.type_expr.name);
                        }
                    }
                    try items.append(allocator, .{
                        .label = fd.name,
                        .kind = @intFromEnum(lsp.CompletionItemKind.Function),
                        .detail = detail_buf.items,
                    });
                },
                .const_decl => |cd| {
                    const kind: u32 = if (cd.value.data == .lambda)
                        @intFromEnum(lsp.CompletionItemKind.Function)
                    else
                        @intFromEnum(lsp.CompletionItemKind.Constant);
                    try items.append(allocator, .{
                        .label = cd.name,
                        .kind = kind,
                    });
                },
                .enum_decl => |ed| {
                    try items.append(allocator, .{
                        .label = ed.name,
                        .kind = @intFromEnum(lsp.CompletionItemKind.Enum),
                    });
                },
                .struct_decl => |sd| {
                    try items.append(allocator, .{
                        .label = sd.name,
                        .kind = @intFromEnum(lsp.CompletionItemKind.Struct),
                    });
                },
                .union_decl => |ud| {
                    try items.append(allocator, .{
                        .label = ud.name,
                        .kind = @intFromEnum(lsp.CompletionItemKind.Struct),
                    });
                },
                .protocol_decl => |pd| {
                    try items.append(allocator, .{
                        .label = pd.name,
                        .kind = @intFromEnum(lsp.CompletionItemKind.Interface),
                    });
                },
                .var_decl => |vd| {
                    try items.append(allocator, .{
                        .label = vd.name,
                        .kind = @intFromEnum(lsp.CompletionItemKind.Variable),
                    });
                },
                else => {},
            }
        }
    }

    fn collectMemberCompletions(self: *Server, items: *std.ArrayList(lsp.CompletionItem), sema: SemaResult, doc: *const Document, name: []const u8) !void {
        if (findSymbolByName(sema.symbols, name)) |symbol| {
            if (sema.symbols[symbol].ty) |symbol_type| {
                const ty = if (symbol_type == .pointer_type and symbol_type.pointer_type.pointee != null) symbol_type.pointer_type.pointee.?.* else symbol_type;
                if (ty == .struct_instance) {
                    const instance = ty.struct_instance;
                    for (instance.field_names, instance.field_types) |field, field_type| try items.append(self.allocator, .{
                        .label = field,
                        .kind = @intFromEnum(lsp.CompletionItemKind.Field),
                        .detail = try field_type.displayName(self.allocator),
                    });
                    const node = instance.key.declaration.info().node.?;
                    for (node.data.struct_decl.methods) |method| {
                        if (method.data == .fn_decl) try items.append(self.allocator, .{
                            .label = method.data.fn_decl.name,
                            .kind = @intFromEnum(lsp.CompletionItemKind.Method),
                        });
                    }
                    return;
                }
            }
        }
        const lookup = self.findSelectedDecl(sema, doc, name) orelse return;
        const node = lookup.node;

        if (node.data == .struct_decl) {
            const sd = node.data.struct_decl;
            for (sd.field_names, 0..) |field_name, fi| {
                const detail: ?[]const u8 = if (fi < sd.field_types.len) blk: {
                    const ft = sd.field_types[fi] orelse break :blk null;
                    break :blk if (ft.data == .type_expr) ft.data.type_expr.name else null;
                } else null;

                try items.append(self.allocator, .{
                    .label = field_name,
                    .kind = @intFromEnum(lsp.CompletionItemKind.Field),
                    .detail = detail,
                });
            }
            for (sd.methods) |method_node| {
                if (method_node.data == .fn_decl) {
                    try items.append(self.allocator, .{
                        .label = method_node.data.fn_decl.name,
                        .kind = @intFromEnum(lsp.CompletionItemKind.Method),
                    });
                }
            }
        } else if (node.data == .enum_decl) {
            const ed = node.data.enum_decl;
            for (ed.variant_names) |variant| {
                try items.append(self.allocator, .{
                    .label = variant,
                    .kind = @intFromEnum(lsp.CompletionItemKind.EnumMember),
                });
            }
        } else if (node.data == .protocol_decl) {
            const pd = node.data.protocol_decl;
            for (pd.methods) |method| {
                // Build detail string: (params) -> ret
                var detail_buf = std.ArrayList(u8).empty;
                try detail_buf.append(self.allocator, '(');
                for (method.param_names, 0..) |pname, pi| {
                    if (pi > 0) try detail_buf.appendSlice(self.allocator, ", ");
                    try detail_buf.appendSlice(self.allocator, pname);
                    if (pi < method.params.len) {
                        try detail_buf.appendSlice(self.allocator, ": ");
                        if (method.params[pi].data == .type_expr) {
                            try detail_buf.appendSlice(self.allocator, method.params[pi].data.type_expr.name);
                        }
                    }
                }
                try detail_buf.append(self.allocator, ')');
                if (method.return_type) |rt| {
                    try detail_buf.appendSlice(self.allocator, " -> ");
                    if (rt.data == .type_expr) {
                        try detail_buf.appendSlice(self.allocator, rt.data.type_expr.name);
                    }
                }
                try items.append(self.allocator, .{
                    .label = method.name,
                    .kind = @intFromEnum(lsp.CompletionItemKind.Method),
                    .detail = detail_buf.items,
                });
            }
        }
    }

    // ---- Signature help ----

    fn handleSignatureHelp(self: *Server, id: ?std.json.Value, params: std.json.Value) !void {
        const req = try self.extractRequest(id, params) orelse return;
        const pos = extractPosition(params) orelse return;
        const id_json = req.id_json;
        const file_path = uriToFilePath(req.uri) orelse "";

        const doc = self.documents.get(file_path) orelse {
            return try self.sendResponse(id_json, "null");
        };

        const offset = positionToOffset(doc.source, pos.line, pos.character) orelse {
            return try self.sendResponse(id_json, "null");
        };

        const call_ctx = findCallContext(doc.source, offset) orelse {
            return try self.sendResponse(id_json, "null");
        };

        // Built-in function signatures
        const builtin_sigs = [_]struct { name: []const u8, label: []const u8, params: []const []const u8 }{
            .{ .name = "@typeOf", .label = "@typeOf(val: $T) -> Type", .params = &.{"val: $T"} },
            .{ .name = "@typeName", .label = "@typeName($T: Type) -> string", .params = &.{"$T: Type"} },
            .{ .name = "@anyElement", .label = "@anyElement(elem: Type, av: any, idx: i64) -> any", .params = &.{ "elem: Type", "av: any", "idx: i64" } },
            .{ .name = "@rawAnyData", .label = "@rawAnyData(av: any) -> *void", .params = &.{"av: any"} },
            .{ .name = "@rawMakeAny", .label = "@rawMakeAny(tp: Type, data: *void) -> any", .params = &.{ "tp: Type", "data: *void" } },
            .{ .name = "@typeInfo", .label = "@typeInfo(T: Type) -> TypeInfo", .params = &.{"T: Type"} },
            .{ .name = "@pointeeType", .label = "@pointeeType(P: Type) -> Type", .params = &.{"P: Type"} },
            .{ .name = "@errorName", .label = "@errorName(e: $T) -> string", .params = &.{"e: $T"} },
            .{ .name = "@errorPayload", .label = "@errorPayload(e: $T) -> any", .params = &.{"e: $T"} },
            .{ .name = "@len", .label = "@len(v: any) -> i64", .params = &.{"v: any"} },
            .{ .name = "@field", .label = "@field(v, idx: i64) -> field type | any", .params = &.{ "v", "idx: i64" } },
            .{ .name = "@inner", .label = "@inner(v: any) -> ?any", .params = &.{"v: any"} },
            .{ .name = "@typeEq", .label = "@typeEq($A: Type, $B: Type) -> bool", .params = &.{ "$A: Type", "$B: Type" } },
            .{ .name = "@unbox", .label = "@unbox($T: Type, v: any) -> T", .params = &.{ "$T: Type", "v: any" } },
            .{ .name = "@tag", .label = "@tag(v: $T) -> $R", .params = &.{"v: $T"} },
            .{ .name = "@convert", .label = "@convert($T: Type, v: $S/Into(T), alloc: Allocator = context.allocator) -> T", .params = &.{ "$T: Type", "v: $S/Into(T)", "alloc: Allocator = context.allocator" } },
            .{ .name = "@reinterpret", .label = "@reinterpret($T: Type, v: $S) -> T", .params = &.{ "$T: Type", "v: $S" } },
            .{ .name = "@This", .label = "@This() -> Type", .params = &.{} },
            .{ .name = "@sizeOf", .label = "@sizeOf($T: Type) -> i64", .params = &.{"$T: Type"} },
            .{ .name = "@alignOf", .label = "@alignOf($T: Type) -> i64", .params = &.{"$T: Type"} },
            .{ .name = "@trap", .label = "@trap() -> noreturn", .params = &.{} },
            .{ .name = "@memcpy", .label = "@memcpy(dst: *void, src: *void, len: $T) -> void", .params = &.{ "dst: *void", "src: *void", "len: $T" } },
            .{ .name = "@memmove", .label = "@memmove(dst: *void, src: *void, len: $T) -> void", .params = &.{ "dst: *void", "src: *void", "len: $T" } },
            .{ .name = "@memset", .label = "@memset(dst: *void, val: u8, len: $T) -> void", .params = &.{ "dst: *void", "val: u8", "len: $T" } },
            .{ .name = "@memcmp", .label = "@memcmp(a: *void, b: *void, len: $T) -> i32", .params = &.{ "a: *void", "b: *void", "len: $T" } },
            .{ .name = "print", .label = "print(fmt: string, args: ..any)", .params = &.{ "fmt: string", "args: ..any" } },
        };
        for (&builtin_sigs) |b| {
            const matches = std.mem.eql(u8, call_ctx.name, b.name) or
                (std.mem.startsWith(u8, call_ctx.name, "std.") and std.mem.eql(u8, call_ctx.name[4..], b.name));
            if (matches) {
                const sig_json = try lsp.signatureHelpJson(self.allocator, b.label, b.params, call_ctx.active_param);
                return try self.sendResponse(id_json, sig_json);
            }
        }

        // Look up function declaration
        const fn_node = self.findFnDeclByName(doc, call_ctx.name);

        if (fn_node) |fd| {
            var label_buf = std.ArrayList(u8).empty;
            try label_buf.appendSlice(self.allocator, fd.name);
            try label_buf.append(self.allocator, '(');

            var param_labels = std.ArrayList([]const u8).empty;
            for (fd.params, 0..) |param, pi| {
                if (pi > 0) try label_buf.appendSlice(self.allocator, ", ");
                const param_start = label_buf.items.len;
                try label_buf.appendSlice(self.allocator, param.name);
                if (param.type_expr.data != .inferred_type) {
                    try label_buf.appendSlice(self.allocator, ": ");
                    if (param.type_expr.data == .type_expr) {
                        try label_buf.appendSlice(self.allocator, param.type_expr.data.type_expr.name);
                    } else {
                        try label_buf.appendSlice(self.allocator, "?");
                    }
                }
                const param_label = try self.allocator.dupe(u8, label_buf.items[param_start..]);
                try param_labels.append(self.allocator, param_label);
            }
            try label_buf.append(self.allocator, ')');

            if (fd.return_type) |rt| {
                try label_buf.appendSlice(self.allocator, " -> ");
                if (rt.data == .type_expr) {
                    try label_buf.appendSlice(self.allocator, rt.data.type_expr.name);
                }
            }

            const sig_json = try lsp.signatureHelpJson(self.allocator, label_buf.items, param_labels.items, call_ctx.active_param);
            return try self.sendResponse(id_json, sig_json);
        }

        try self.sendResponse(id_json, "null");
    }

    // ---- Semantic tokens ----

    fn handleSemanticTokens(self: *Server, id: ?std.json.Value, params: std.json.Value) !void {
        const ctx = try self.extractRequest(id, params) orelse return;
        const id_json = ctx.id_json;
        const file_path = uriToFilePath(ctx.uri) orelse "";

        const doc = self.documents.get(file_path) orelse {
            return try self.sendResponse(id_json, "{\"data\":[]}");
        };
        const sema = doc.sema orelse {
            return try self.sendResponse(id_json, "{\"data\":[]}");
        };

        const data = try self.semanticTokenData(doc, sema);
        const result_json = try lsp.semanticTokensJson(self.allocator, data);
        try self.sendResponse(id_json, result_json);
    }

    /// The `textDocument/semanticTokens/full` delta stream for `doc`, walked
    /// over its retained token vector.
    fn semanticTokenData(self: *Server, doc: *const Document, sema: SemaResult) ![]const u32 {
        var data = std.ArrayList(u32).empty;
        var prev_line: u32 = 0;
        var prev_char: u32 = 0;

        var i = doc.tokens.first();
        while (doc.tokens.tag(i) != .eof) : (i = doc.tokens.next(i)) {
            const s = doc.tokens.start(i);
            const e = doc.tokens.end(i);

            switch (doc.tokens.tag(i)) {
                .string_literal, .raw_string_literal, .multiline_string_literal => {
                    try emitStringParts(&data, self.allocator, doc.source, s, e, &prev_line, &prev_char);
                    continue;
                },
                else => {},
            }

            const token_type = classifyToken(doc.tokens.token(i), sema, doc.source) orelse continue;
            try emitToken(&data, self.allocator, doc.source, s, e, token_type, &prev_line, &prev_char);
        }

        return data.items;
    }

    // ---- Inlay hints ----

    fn handleInlayHint(self: *Server, id: ?std.json.Value, params: std.json.Value) !void {
        const ctx = try self.extractRequest(id, params) orelse return;
        const id_json = ctx.id_json;
        const file_path = uriToFilePath(ctx.uri) orelse "";

        const doc = self.documents.get(file_path) orelse {
            return try self.sendResponse(id_json, "[]");
        };
        const sema = doc.sema orelse doc.last_good_sema orelse {
            return try self.sendResponse(id_json, "[]");
        };
        const root = doc.root orelse {
            return try self.sendResponse(id_json, "[]");
        };

        var hints = std.ArrayList(lsp.InlayHint).empty;
        collectInlayHints(self.allocator, root, sema.symbols, sema.fn_signatures, doc.source, &hints);
        self.collectCallHints(doc, root, &hints);
        const result_json = try lsp.inlayHintsJson(self.allocator, hints.items);
        try self.sendResponse(id_json, result_json);
    }

    fn collectInlayHints(
        allocator: std.mem.Allocator,
        node: *const sx.ast.Node,
        symbols: []const sx.sema.Symbol,
        fn_signatures: sx.sema.Registry(sx.sema.FnSignature),
        source: [:0]const u8,
        hints: *std.ArrayList(lsp.InlayHint),
    ) void {
        switch (node.data) {
            .root => |r| {
                for (r.decls) |decl| collectInlayHints(allocator, decl, symbols, fn_signatures, source, hints);
            },
            .block => |b| {
                for (b.stmts) |stmt| collectInlayHints(allocator, stmt, symbols, fn_signatures, source, hints);
            },
            .fn_decl => |fd| {
                collectInlayHints(allocator, fd.body, symbols, fn_signatures, source, hints);
                // Return type hint for arrow functions without explicit return type
                if (fd.return_type == null and fd.is_arrow) {
                    if (fn_signatures.get(fd.name)) |sig| {
                        if (sig.return_type != .void_type) {
                            addReturnTypeHint(allocator, node.span, source, sig.return_type, hints);
                        }
                    }
                }
            },
            .lambda => |lm| {
                collectInlayHints(allocator, lm.body, symbols, fn_signatures, source, hints);
            },
            .if_expr => |ie| {
                if (ie.binding_name) |bname| {
                    addBindingHint(allocator, bname, node.span, symbols, source, hints);
                }
                collectInlayHints(allocator, ie.then_branch, symbols, fn_signatures, source, hints);
                if (ie.else_branch) |eb| collectInlayHints(allocator, eb, symbols, fn_signatures, source, hints);
            },
            .while_expr => |we| {
                if (we.binding_name) |bname| {
                    addBindingHint(allocator, bname, node.span, symbols, source, hints);
                }
                collectInlayHints(allocator, we.body, symbols, fn_signatures, source, hints);
            },
            .for_expr => |fe| {
                for (fe.captures) |cap| {
                    if (cap.type_annotation != null) continue;
                    if (!std.mem.eql(u8, cap.name, "_")) {
                        addForCaptureHint(allocator, cap.name, node.span, symbols, source, hints);
                    }
                }
                collectInlayHints(allocator, fe.body, symbols, fn_signatures, source, hints);
            },
            .struct_decl => |sd| {
                for (sd.methods) |m| collectInlayHints(allocator, m, symbols, fn_signatures, source, hints);
            },
            .var_decl => |vd| {
                // Only show hint when type is inferred (:= syntax)
                if (vd.type_annotation != null) return;
                if (vd.value == null) return;
                addHintForDecl(allocator, vd.name, node.span, symbols, source, hints, true);
            },
            .const_decl => |cd| {
                // Skip if explicit type annotation
                if (cd.type_annotation != null) return;
                // Handle lambda with return type hint
                if (cd.value.data == .lambda) {
                    const lam = cd.value.data.lambda;
                    collectInlayHints(allocator, lam.body, symbols, fn_signatures, source, hints);
                    if (lam.return_type == null) {
                        if (fn_signatures.get(cd.name)) |sig| {
                            if (sig.return_type != .void_type) {
                                addReturnTypeHint(allocator, cd.value.span, source, sig.return_type, hints);
                            }
                        }
                    }
                    return;
                }
                // Struct methods carry their own bodies — descend so locals
                // (and `for` captures) inside them get hints too.
                if (cd.value.data == .struct_decl) {
                    for (cd.value.data.struct_decl.methods) |m| {
                        collectInlayHints(allocator, m, symbols, fn_signatures, source, hints);
                    }
                    return;
                }
                // Skip functions, types, structs, enums, unions, comptime, extern, library
                switch (cd.value.data) {
                    .fn_decl,
                    .type_expr,
                    .struct_decl,
                    .enum_decl,
                    .union_decl,
                    .comptime_expr,
                    .library_decl,
                    => return,
                    else => {},
                }
                addHintForDecl(allocator, cd.name, node.span, symbols, source, hints, false);
            },
            else => {},
        }
    }

    fn addHintForDecl(
        allocator: std.mem.Allocator,
        name: []const u8,
        span: sx.ast.Span,
        symbols: []const sx.sema.Symbol,
        source: [:0]const u8,
        hints: *std.ArrayList(lsp.InlayHint),
        is_colon_equal: bool,
    ) void {
        // Find symbol by matching span start
        const sym = findSymbolAtSpan(symbols, span.start, name) orelse return;
        const ty = sym.ty orelse return;

        // Skip void types — not useful to display
        if (ty == .void_type) return;

        const type_name = ty.displayName(allocator) catch return;

        if (is_colon_equal) {
            // For `:=` declarations: place hint between `:` and `=`
            // Scan from after the name to find `:=`
            var pos = span.start + @as(u32, @intCast(name.len));
            while (pos + 1 < source.len) : (pos += 1) {
                if (source[pos] == ':' and source[pos + 1] == '=') {
                    // Place hint at the `=` position (between `:` and `=`)
                    const eq_offset = pos + 1;
                    const loc = sx.errors.SourceLoc.compute(source, eq_offset);
                    if (loc.line == 0 or loc.col == 0) return;
                    hints.append(allocator, .{
                        .line = loc.line - 1,
                        .character = loc.col - 1,
                        .label = type_name,
                        .padding_left = true,
                        .padding_right = true,
                    }) catch {};
                    return;
                }
            }
        } else {
            // For `::` declarations: place hint between first `:` and second `:`
            var pos = span.start + @as(u32, @intCast(name.len));
            while (pos + 1 < source.len) : (pos += 1) {
                if (source[pos] == ':' and source[pos + 1] == ':') {
                    const second_colon = pos + 1;
                    const loc = sx.errors.SourceLoc.compute(source, second_colon);
                    if (loc.line == 0 or loc.col == 0) return;
                    hints.append(allocator, .{
                        .line = loc.line - 1,
                        .character = loc.col - 1,
                        .label = type_name,
                        .padding_left = true,
                        .padding_right = true,
                    }) catch {};
                    return;
                }
            }
        }
    }

    fn addBindingHint(
        allocator: std.mem.Allocator,
        name: []const u8,
        span: sx.ast.Span,
        symbols: []const sx.sema.Symbol,
        source: [:0]const u8,
        hints: *std.ArrayList(lsp.InlayHint),
    ) void {
        // Look up symbol by name + span (sema stores binding with if/while node span)
        const sym = findSymbolAtSpan(symbols, span.start, name) orelse return;
        const ty = sym.ty orelse return;
        if (ty == .void_type) return;

        const type_name = ty.displayName(allocator) catch return;

        // Scan from span start to find the `:=` used in the binding
        var pos = span.start;
        while (pos + 1 < source.len) : (pos += 1) {
            if (source[pos] == ':' and source[pos + 1] == '=') {
                const eq_offset = pos + 1;
                const loc = sx.errors.SourceLoc.compute(source, eq_offset);
                if (loc.line == 0 or loc.col == 0) return;
                hints.append(allocator, .{
                    .line = loc.line - 1,
                    .character = loc.col - 1,
                    .label = type_name,
                    .padding_left = true,
                    .padding_right = true,
                }) catch {};
                return;
            }
        }
    }

    /// Hint for a `for` loop capture (`for m in xs` → `m: T`). The capture has
    /// no `:=`/`::`, so the label carries its own colon and lands right after
    /// the capture name, whose slice points into `source`.
    fn addForCaptureHint(
        allocator: std.mem.Allocator,
        name: []const u8,
        span: sx.ast.Span,
        symbols: []const sx.sema.Symbol,
        source: [:0]const u8,
        hints: *std.ArrayList(lsp.InlayHint),
    ) void {
        const sym = findSymbolAtSpan(symbols, span.start, name) orelse return;
        const ty = sym.ty orelse return;
        if (ty == .void_type) return;
        const type_name = ty.displayName(allocator) catch return;
        const label = std.fmt.allocPrint(allocator, ": {s}", .{type_name}) catch return;

        const base = @intFromPtr(source.ptr);
        const np = @intFromPtr(name.ptr);
        if (np < base or np + name.len > base + source.len) return;
        const end_offset: u32 = @intCast(np - base + name.len);
        const loc = sx.errors.SourceLoc.compute(source, end_offset);
        if (loc.line == 0 or loc.col == 0) return;
        hints.append(allocator, .{
            .line = loc.line - 1,
            .character = loc.col - 1,
            .label = label,
            .padding_left = false,
            .padding_right = false,
        }) catch {};
    }

    fn addReturnTypeHint(
        allocator: std.mem.Allocator,
        span: sx.ast.Span,
        source: [:0]const u8,
        return_type: sx.types.Type,
        hints: *std.ArrayList(lsp.InlayHint),
    ) void {
        // Find '(' from span start
        var pos: u32 = span.start;
        while (pos < source.len and source[pos] != '(') : (pos += 1) {}
        if (pos >= source.len) return;

        // Match nested parens to find closing ')'
        var depth: u32 = 0;
        while (pos < source.len) : (pos += 1) {
            if (source[pos] == '(') {
                depth += 1;
            } else if (source[pos] == ')') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (pos >= source.len or depth != 0) return;

        // Place hint right after ')'
        const loc = sx.errors.SourceLoc.compute(source, pos + 1);
        if (loc.line == 0 or loc.col == 0) return;

        const type_name = return_type.displayName(allocator) catch return;
        const label = std.fmt.allocPrint(allocator, "-> {s}", .{type_name}) catch return;

        hints.append(allocator, .{
            .line = loc.line - 1,
            .character = loc.col - 1,
            .label = label,
            .kind = 1,
            .padding_left = true,
            .padding_right = true,
        }) catch {};
    }

    fn findSymbolAtSpan(symbols: []const sx.sema.Symbol, span_start: u32, name: []const u8) ?sx.sema.Symbol {
        for (symbols) |sym| {
            if (sym.def_span.start == span_start and std.mem.eql(u8, sym.name, name)) {
                return sym;
            }
        }
        return null;
    }

    // ---- Parameter name hints at call sites ----

    fn collectCallHints(self: *Server, doc: *const Document, node: *const sx.ast.Node, hints: *std.ArrayList(lsp.InlayHint)) void {
        switch (node.data) {
            .root => |r| {
                for (r.decls) |decl| self.collectCallHints(doc, decl, hints);
            },
            .block => |b| {
                for (b.stmts) |stmt| self.collectCallHints(doc, stmt, hints);
            },
            .fn_decl => |fd| {
                self.collectCallHints(doc, fd.body, hints);
            },
            .lambda => |lm| {
                self.collectCallHints(doc, lm.body, hints);
            },
            .if_expr => |ie| {
                self.collectCallHints(doc, ie.condition, hints);
                self.collectCallHints(doc, ie.then_branch, hints);
                if (ie.else_branch) |eb| self.collectCallHints(doc, eb, hints);
            },
            .while_expr => |we| {
                self.collectCallHints(doc, we.condition, hints);
                self.collectCallHints(doc, we.body, hints);
            },
            .for_expr => |fe| {
                for (fe.iterables) |it| {
                    self.collectCallHints(doc, it.expr, hints);
                    if (it.range_end) |re| self.collectCallHints(doc, re, hints);
                }
                self.collectCallHints(doc, fe.body, hints);
            },
            .var_decl => |vd| {
                if (vd.value) |val| self.collectCallHints(doc, val, hints);
            },
            .const_decl => |cd| {
                self.collectCallHints(doc, cd.value, hints);
            },
            .return_expr => |rs| {
                if (rs.value) |val| self.collectCallHints(doc, val, hints);
            },
            .assignment => |a| {
                self.collectCallHints(doc, a.value, hints);
            },
            .binary_op => |bop| {
                self.collectCallHints(doc, bop.lhs, hints);
                self.collectCallHints(doc, bop.rhs, hints);
            },
            .cast_expr => |c| {
                self.collectCallHints(doc, c.operand, hints);
            },
            .unary_op => |uop| {
                self.collectCallHints(doc, uop.operand, hints);
            },
            .call => |c| {
                // Recurse into arguments (they may contain nested calls)
                for (c.args) |arg| self.collectCallHints(doc, arg, hints);
                // Emit parameter name hints for this call
                self.emitCallParamHints(doc, c, hints);
            },
            .push_stmt => |ps| {
                self.collectCallHints(doc, ps.context_expr, hints);
                self.collectCallHints(doc, ps.body, hints);
            },
            .defer_stmt => |ds| {
                self.collectCallHints(doc, ds.expr, hints);
            },
            else => {},
        }
    }

    fn emitCallParamHints(self: *Server, doc: *const Document, call: sx.ast.Call, hints: *std.ArrayList(lsp.InlayHint)) void {
        if (call.args.len == 0) return;

        // Resolve callee name and find function declaration
        var param_offset: usize = 0;
        const fd = self.resolveCallTarget(doc, call, &param_offset) orelse return;

        // Emit hints for each argument
        for (call.args, 0..) |arg, i| {
            const param_idx = i + param_offset;
            if (param_idx >= fd.params.len) break;

            const param = fd.params[param_idx];

            // Skip variadic params
            if (param.is_variadic) break;

            // Skip if arg is an identifier matching the param name
            if (arg.data == .identifier) {
                if (std.mem.eql(u8, arg.data.identifier.name, param.name)) continue;
            }

            // Skip _ params
            if (std.mem.eql(u8, param.name, "_")) continue;

            const loc = sx.errors.SourceLoc.compute(doc.source, arg.span.start);
            if (loc.line == 0 or loc.col == 0) continue;

            const label = std.fmt.allocPrint(self.allocator, "{s}:", .{param.name}) catch continue;
            hints.append(self.allocator, .{
                .line = loc.line - 1,
                .character = loc.col - 1,
                .label = label,
                .padding_left = false,
            }) catch {};
        }
    }

    fn resolveCallTarget(self: *Server, doc: *const Document, call: sx.ast.Call, param_offset: *usize) ?sx.ast.FnDecl {
        param_offset.* = 0;

        if (call.callee.data == .identifier) {
            const name = call.callee.data.identifier.name;
            return self.findFnDeclByName(doc, name);
        }

        if (call.callee.data == .field_access) {
            const fa = call.callee.data.field_access;

            // Try namespaced: "ns.func"
            if (fa.object.data == .identifier) {
                const ns_name = fa.object.data.identifier.name;
                const qualified = std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ ns_name, fa.field }) catch return null;
                if (self.findFnDeclByName(doc, qualified)) |fd| {
                    return fd;
                }
            }

            // Try UFCS: bare function name, skip first param (receiver)
            if (self.findFnDeclByName(doc, fa.field)) |fd| {
                if (fd.params.len == call.args.len + 1) {
                    param_offset.* = 1;
                }
                return fd;
            }
        }

        return null;
    }

    fn classifyToken(tok: sx.token.Token, sema: SemaResult, source: [:0]const u8) ?u32 {
        const ST = lsp.SemanticTokenType;
        return switch (tok.tag.family()) {
            .keyword, .directive => ST.keyword,
            .type_keyword => ST.type_,
            .number => ST.number,
            .operator => ST.operator_,
            .identifier => classifyIdentifier(tok, sema, source),
            .string, .punctuation, .eof, .invalid => null,
        };
    }

    fn classifyIdentifier(tok: sx.token.Token, sema: SemaResult, source: [:0]const u8) ?u32 {
        const ST = lsp.SemanticTokenType;
        const offset = tok.loc.start;
        if (tok.loc.start >= source.len or tok.loc.end > source.len or tok.loc.start >= tok.loc.end) return null;
        const name = source[tok.loc.start..tok.loc.end];

        if (sx.sema.findReferenceAtOffset(sema.references, offset)) |ref_idx| {
            const si = sema.references[ref_idx].symbol_index;
            if (si >= sema.symbols.len) return null;
            const sym = sema.symbols[si];
            return symbolKindToTokenType(sym.kind);
        }

        for (sema.symbols) |sym| {
            if (sym.def_span.start == offset and std.mem.eql(u8, sym.name, name)) {
                return symbolKindToTokenType(sym.kind);
            }
        }

        if (sx.types.Type.fromName(name) != null) {
            return ST.type_;
        }

        // Uppercase identifiers are conventionally types
        if (name.len > 0 and name[0] >= 'A' and name[0] <= 'Z') {
            return ST.type_;
        }

        return null;
    }

    fn symbolKindToTokenType(kind: sx.sema.SymbolKind) u32 {
        const ST = lsp.SemanticTokenType;
        return switch (kind) {
            .function => ST.function,
            .variable => ST.variable,
            .constant => ST.variable,
            .param => ST.parameter,
            .enum_type => ST.enum_,
            .struct_type => ST.struct_,
            .constraint_type, .interface_type => ST.interface,
            .type_alias => ST.type_,
            .namespace => ST.namespace,
        };
    }

    fn emitToken(
        data: *std.ArrayList(u32),
        allocator: std.mem.Allocator,
        source: [:0]const u8,
        start: u32,
        end: u32,
        token_type: u32,
        prev_line: *u32,
        prev_char: *u32,
    ) !void {
        if (start >= source.len or end > source.len or start >= end) return;
        const loc = sx.errors.SourceLoc.compute(source, start);
        if (loc.line == 0 or loc.col == 0) return;
        const line = loc.line - 1;
        const col = loc.col - 1;
        const length = end - start;

        if (line < prev_line.*) return;
        const delta_line = line - prev_line.*;
        const delta_char = if (delta_line == 0) (if (col >= prev_char.*) col - prev_char.* else return) else col;

        try data.append(allocator, delta_line);
        try data.append(allocator, delta_char);
        try data.append(allocator, length);
        try data.append(allocator, token_type);
        try data.append(allocator, 0);

        prev_line.* = line;
        prev_char.* = col;
    }

    fn emitStringSegment(
        data: *std.ArrayList(u32),
        allocator: std.mem.Allocator,
        source: [:0]const u8,
        seg_start: u32,
        seg_end: u32,
        token_type: u32,
        prev_line: *u32,
        prev_char: *u32,
    ) !void {
        var line_start = seg_start;
        var pos = seg_start;
        while (pos < seg_end) : (pos += 1) {
            if (source[pos] == '\n') {
                if (pos + 1 > line_start) {
                    try emitToken(data, allocator, source, line_start, pos + 1, token_type, prev_line, prev_char);
                }
                line_start = pos + 1;
            }
        }
        if (line_start < seg_end) {
            try emitToken(data, allocator, source, line_start, seg_end, token_type, prev_line, prev_char);
        }
    }

    fn emitStringParts(
        data: *std.ArrayList(u32),
        allocator: std.mem.Allocator,
        source: [:0]const u8,
        tok_start: u32,
        tok_end: u32,
        prev_line: *u32,
        prev_char: *u32,
    ) !void {
        const ST = lsp.SemanticTokenType;
        var pos = tok_start;
        var seg_start = tok_start;
        var in_interp = false;

        while (pos < tok_end) : (pos += 1) {
            if (in_interp) {
                if (source[pos] == '}') {
                    in_interp = false;
                    seg_start = pos + 1;
                }
            } else {
                if (source[pos] == '\\' and pos + 1 < tok_end) {
                    pos += 1;
                } else if (source[pos] == '{') {
                    if (pos > seg_start) {
                        try emitStringSegment(data, allocator, source, seg_start, pos, ST.string_, prev_line, prev_char);
                    }
                    in_interp = true;
                }
            }
        }

        if (!in_interp and seg_start < tok_end) {
            try emitStringSegment(data, allocator, source, seg_start, tok_end, ST.string_, prev_line, prev_char);
        }
    }

    // ---- Core analysis pipeline ----

    /// Refresh the editor index for a document (symbols/references/types that
    /// power navigation, completion, hover, and token classification). Publishes
    /// no diagnostics — authoritative diagnostics come only from the canonical
    /// compiler pipeline in `runProjectCheck`.
    fn refreshEditorIndex(self: *Server, uri: []const u8, text: []const u8, version: i64) !void {
        const file_path = uriToFilePath(uri) orelse "";
        const doc = try self.documents.openOrUpdate(file_path, text, version);
        self.documents.analyzeDocument(doc) catch {};
    }

    fn sendDiagnostics(self: *Server, uri: []const u8, diagnostics: []const lsp.Diagnostic) !void {
        const params_json = try lsp.publishDiagnosticsJson(self.allocator, uri, diagnostics);
        const body = try lsp.jsonRpcNotification(self.allocator, "textDocument/publishDiagnostics", params_json);
        try self.transport.writeMessage(body);
    }

    const ProjectDiag = struct {
        file_path: []const u8,
        range: lsp.Range,
        severity: u32,
        message: []const u8,
    };

    /// Compile the whole program from `entry_path` and return its diagnostics,
    /// each attributed (via `source_file`) to the file it belongs to. A single
    /// module can't be lowered on its own — lowering only type-checks functions
    /// reachable from a root — so we drive the entry and map results back. A
    /// bundled help is folded into its primary's message. Pure of transport, so
    /// it is unit-testable; empty on a parse failure or unreadable entry. The
    /// compilation lives in an arena over `documents.backing` that is freed on
    /// return; the diagnostics are copied into `self.allocator`.
    fn collectProjectDiagnostics(self: *Server, entry_path: []const u8) []const ProjectDiag {
        const entry_doc = self.documents.getOrLoad(entry_path) catch return &.{};
        var check = std.heap.ArenaAllocator.init(self.documents.backing);
        defer check.deinit();
        var comp = sx.core.Compilation.init(check.allocator(), self.io, entry_path, entry_doc.source, .{}, self.stdlib_paths);
        defer comp.deinit();
        comp.parse() catch return &.{};
        comp.resolveImports() catch {};
        _ = comp.lowerToIR() catch {};

        var out = std.ArrayList(ProjectDiag).empty;
        for (comp.diagnostics.items.items, 0..) |d, i| {
            if (d.level == .note or d.level == .help) continue;
            const span = d.span orelse continue;
            const file_path = d.source_file orelse entry_path;
            const src = comp.import_sources.get(file_path) orelse entry_doc.source;
            var message = d.message;
            for (comp.diagnostics.items.items) |h| {
                if (h.level == .help and h.primary == i) {
                    message = std.fmt.allocPrint(check.allocator(), "{s} — {s}", .{ message, h.message }) catch message;
                    break;
                }
            }
            out.append(self.allocator, .{
                .file_path = self.allocator.dupe(u8, file_path) catch continue,
                .range = spanToRange(src, span),
                .severity = switch (d.level) {
                    .err => 1,
                    .warn => 2,
                    .note => 3,
                    .help => 4,
                },
                .message = self.allocator.dupe(u8, message) catch continue,
            }) catch {};
        }
        return out.toOwnedSlice(self.allocator) catch &.{};
    }

    /// Drive the whole-program check from the workspace entry point and publish
    /// the real compiler's diagnostics per file. Runs on open and save; this is
    /// the sole source of LSP diagnostics (the editor index publishes none).
    fn runProjectCheck(self: *Server) void {
        if (self.root_path.len == 0) return;
        const entry_path = std.fmt.allocPrint(self.allocator, "{s}/main.sx", .{self.root_path}) catch return;

        var by_file = std.StringHashMap(std.ArrayList(lsp.Diagnostic)).init(self.allocator);
        for (self.collectProjectDiagnostics(entry_path)) |pd| {
            const gop = by_file.getOrPut(pd.file_path) catch continue;
            if (!gop.found_existing) gop.value_ptr.* = std.ArrayList(lsp.Diagnostic).empty;
            gop.value_ptr.append(self.allocator, .{ .range = pd.range, .severity = pd.severity, .message = pd.message }) catch {};
        }

        const arena = doc_mod.SharedArena.create(self.documents.backing) catch return;
        var new_uris = std.StringHashMap(void).init(arena.allocator());
        var it = by_file.iterator();
        while (it.next()) |entry| {
            const uri = self.fileUri(entry.key_ptr.*) catch continue;
            self.sendDiagnostics(uri, entry.value_ptr.items) catch {};
            new_uris.put(arena.allocator().dupe(u8, uri) catch continue, {}) catch {};
        }
        // Clear any file that reported errors last time but doesn't now.
        var pit = self.project_diag_uris.iterator();
        while (pit.next()) |entry| {
            if (!new_uris.contains(entry.key_ptr.*)) {
                self.sendDiagnostics(entry.key_ptr.*, &.{}) catch {};
            }
        }
        self.project_diag_uris = new_uris;
        if (self.project_diag_arena) |previous| previous.release();
        self.project_diag_arena = arena;
    }

    // ---- Symbol resolution helpers ----

    fn sendDeclarationLocation(self: *Server, id_json: []const u8, doc: *const Document, decl: sx.sema.Declaration, origin_span: sx.ast.Span) !bool {
        const info = decl.info();
        const target = if (info.source) |source| self.documents.get(source) orelse return false else doc;
        if (target.c_source_locations.get(info.name)) |location|
            return self.sendCSourceLocation(id_json, location, origin_span, doc.source);
        return self.sendSpanLocation(id_json, target, info.span orelse return false, doc, origin_span);
    }

    /// Send a Location response for a symbol, resolving to the correct file via origin.
    fn sendSymbolLocation(self: *Server, id_json: []const u8, doc: *const Document, sym: sx.sema.Symbol) !bool {
        return self.sendSymbolLocationWithOrigin(id_json, doc, sym, null);
    }

    fn sendSymbolLocationWithOrigin(self: *Server, id_json: []const u8, doc: *const Document, sym: sx.sema.Symbol, origin_span: ?sx.ast.Span) !bool {
        if (sym.origin) |origin_path| {
            const origin_doc = self.documents.get(origin_path) orelse return false;
            const target_range = spanToRange(origin_doc.source, sym.def_span);
            const target_uri = try self.fileUri(origin_path);
            if (origin_span) |os| {
                const src_range = spanToRange(doc.source, os);
                const loc_json = try lsp.locationLinkJson(self.allocator, target_uri, target_range, src_range);
                try self.sendResponse(id_json, loc_json);
            } else {
                const loc_json = try lsp.locationJson(self.allocator, target_uri, target_range);
                try self.sendResponse(id_json, loc_json);
            }
            return true;
        } else {
            const target_range = spanToRange(doc.source, sym.def_span);
            const target_uri = try self.fileUri(doc.path);
            if (origin_span) |os| {
                const src_range = spanToRange(doc.source, os);
                const loc_json = try lsp.locationLinkJson(self.allocator, target_uri, target_range, src_range);
                try self.sendResponse(id_json, loc_json);
            } else {
                const loc_json = try lsp.locationJson(self.allocator, target_uri, target_range);
                try self.sendResponse(id_json, loc_json);
            }
            return true;
        }
    }

    /// Send a go-to-definition response pointing to a C header source location.
    fn sendCSourceLocation(self: *Server, id_json: []const u8, cloc: sx.c_import.CSourceLocation, origin_span: ?sx.ast.Span, origin_source: [:0]const u8) !bool {
        // Resolve to absolute path if relative
        const abs_path = if (cloc.file.len > 0 and cloc.file[0] != '/')
            try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.root_path, cloc.file })
        else
            cloc.file;
        const target_uri = try self.fileUri(abs_path);
        const line: u32 = if (cloc.line > 0) cloc.line - 1 else 0; // LSP lines are 0-based
        const target_range = lsp.Range{
            .start = .{ .line = line, .character = 0 },
            .end = .{ .line = line, .character = 0 },
        };
        if (origin_span) |os| {
            const src_range = spanToRange(origin_source, os);
            const loc_json = try lsp.locationLinkJson(self.allocator, target_uri, target_range, src_range);
            try self.sendResponse(id_json, loc_json);
        } else {
            const loc_json = try lsp.locationJson(self.allocator, target_uri, target_range);
            try self.sendResponse(id_json, loc_json);
        }
        return true;
    }

    /// Resolve which document a symbol belongs to (for hover/source lookup).
    fn resolveSymbolDoc(self: *Server, doc: *const Document, sym: sx.sema.Symbol) *const Document {
        if (sym.origin) |origin_path| {
            return self.documents.get(origin_path) orelse doc;
        }
        return doc;
    }

    const DeclLookup = struct { node: *sx.ast.Node, doc: *const Document };

    fn findSelectedDecl(self: *Server, sema: SemaResult, doc: *const Document, name: []const u8) ?DeclLookup {
        const decl = sema.selection.select(name) orelse return null;
        const info = decl.info();
        const node = info.node orelse return null;
        const target = if (info.source) |source| self.documents.get(source) orelse return null else doc;
        return .{ .node = @constCast(node), .doc = target };
    }

    /// Send a go-to-definition response for a struct method, field, or enum variant.
    fn sendMemberLocation(self: *Server, id_json: []const u8, lookup: DeclLookup, member_name: []const u8, origin_doc: *const Document, origin: sx.ast.Span) !bool {
        if (lookup.node.data == .struct_decl) {
            const sd = lookup.node.data.struct_decl;
            // Check methods
            for (sd.methods) |method_node| {
                if (method_node.data == .fn_decl) {
                    if (std.mem.eql(u8, method_node.data.fn_decl.name, member_name)) {
                        return self.sendSpanLocation(id_json, lookup.doc, method_node.span, origin_doc, origin);
                    }
                }
            }
            for (sd.field_names, sd.field_name_starts) |fname, fstart| {
                if (std.mem.eql(u8, fname, member_name)) {
                    const site = lookup.doc.tokens.tokenAtStart(fstart) orelse return false;
                    return self.sendSpanLocation(id_json, lookup.doc, .{ .start = fstart, .end = lookup.doc.tokens.end(site) }, origin_doc, origin);
                }
            }
        } else if (lookup.node.data == .enum_decl) {
            const ed = lookup.node.data.enum_decl;
            for (ed.variant_names) |v| {
                if (std.mem.eql(u8, v, member_name)) {
                    return self.sendSpanLocation(id_json, lookup.doc, lookup.node.span, origin_doc, origin);
                }
            }
        } else if (lookup.node.data == .union_decl) {
            const ud = lookup.node.data.union_decl;
            for (ud.field_names) |fname| {
                if (std.mem.eql(u8, fname, member_name)) {
                    return self.sendSpanLocation(id_json, lookup.doc, lookup.node.span, origin_doc, origin);
                }
            }
        }
        return false;
    }

    // ---- Context extension support (design/context-extension.md, LSP unit) ----
    //
    // Context fields are PROGRAM-GLOBAL — no import gating — so every
    // lookup here spans the whole document store — the server's workspace is
    // the editor-side approximation of "the compilation". The heavy lifting
    // rides sema's (owner, name) member-ref index: `@context.extend` records
    // a member DEF owned by "Context", `context.field` reads and push-literal
    // field names record member USES, and references fall out of the existing
    // cross-document member machinery with no code here.

    const ContextExtendHit = struct { doc: *const Document, ce: sx.ast.ContextExtendDecl, span: sx.ast.Span };

    /// Find the `@context.extend <name>` declaration across all loaded
    /// documents. Deterministic on multi-hit (a compile error anyway): the
    /// lexicographically-smallest declaring path wins.
    fn findContextExtendDecl(store: *DocumentStore, name: []const u8) ?ContextExtendHit {
        var best: ?ContextExtendHit = null;
        var it = store.by_path.iterator();
        while (it.next()) |entry| {
            const odoc = entry.value_ptr.*;
            const root = odoc.root orelse continue;
            if (root.data != .root) continue;
            for (root.data.root.decls) |decl| {
                if (decl.data != .context_extend_decl) continue;
                const ce = decl.data.context_extend_decl;
                if (!std.mem.eql(u8, ce.name, name)) continue;
                if (best == null or std.mem.order(u8, odoc.path, best.?.doc.path) == .lt) {
                    best = .{ .doc = odoc, .ce = ce, .span = decl.span };
                }
            }
        }
        return best;
    }

    /// Every `@context.extend` declaration in the store, in sort order
    /// (declaring path, field name) — the completion / enumeration source.
    fn collectContextExtendDecls(store: *DocumentStore, allocator: std.mem.Allocator) []ContextExtendHit {
        var hits = std.ArrayList(ContextExtendHit).empty;
        var it = store.by_path.iterator();
        while (it.next()) |entry| {
            const odoc = entry.value_ptr.*;
            const root = odoc.root orelse continue;
            if (root.data != .root) continue;
            for (root.data.root.decls) |decl| {
                if (decl.data != .context_extend_decl) continue;
                hits.append(allocator, .{ .doc = odoc, .ce = decl.data.context_extend_decl, .span = decl.span }) catch return &.{};
            }
        }
        std.sort.insertion(ContextExtendHit, hits.items, {}, struct {
            fn lt(_: void, a: ContextExtendHit, b: ContextExtendHit) bool {
                return switch (std.mem.order(u8, a.doc.path, b.doc.path)) {
                    .lt => true,
                    .gt => false,
                    .eq => std.mem.order(u8, a.ce.name, b.ce.name) == .lt,
                };
            }
        }.lt);
        return hits.toOwnedSlice(allocator) catch &.{};
    }

    /// The member-ref DEF site for (owner, name) across all loaded documents
    /// — `@context.extend` decls and struct-decl fields both record one.
    fn findMemberDefAcrossDocs(store: *DocumentStore, owner: []const u8, name: []const u8, declaration: ?sx.sema.Declaration) ?struct { doc: *const Document, span: sx.ast.Span } {
        var it = store.by_path.iterator();
        while (it.next()) |entry| {
            const odoc = entry.value_ptr.*;
            const osema = odoc.sema orelse continue;
            for (osema.member_refs) |mr| {
                if (!mr.is_def) continue;
                if (declaration) |d| {
                    if (!std.meta.eql(mr.declaration, @as(?sx.sema.Declaration, d))) continue;
                } else if (!std.mem.eql(u8, mr.owner, owner)) continue;
                if (!std.mem.eql(u8, mr.name, name)) continue;
                return .{ .doc = odoc, .span = mr.span };
            }
        }
        return null;
    }

    /// The non-def member ref under the cursor, if any.
    fn memberUseAt(sema: *const SemaResult, offset: u32) ?sx.sema.MemberRef {
        for (sema.member_refs) |mr| {
            if (mr.is_def) continue;
            if (offset < mr.span.start or offset >= mr.span.end) continue;
            return mr;
        }
        return null;
    }

    /// Go-to-definition for a Context field named `member`: the
    /// `@context.extend` declaration (extension fields) or the builtin field's
    /// member DEF in core.sx's Context struct.
    fn sendContextFieldDef(self: *Server, id_json: []const u8, origin_doc: *const Document, member: []const u8, origin: sx.ast.Span) !bool {
        self.documents.loadWorkspaceFiles();
        if (findContextExtendDecl(&self.documents, member)) |hit| {
            return self.sendSpanLocation(id_json, hit.doc, hit.ce.name_span, origin_doc, origin);
        }
        if (findMemberDefAcrossDocs(&self.documents, "Context", member, null)) |def| {
            return self.sendSpanLocation(id_json, def.doc, def.span, origin_doc, origin);
        }
        return false;
    }

    /// Hover for a Context field: the declaration spelling (name, type,
    /// default) + the declaring module — or the builtin field's struct hover.
    fn formatContextFieldHover(self: *Server, doc: *const Document, member: []const u8) !?[]const u8 {
        self.documents.loadWorkspaceFiles();
        if (findContextExtendDecl(&self.documents, member)) |hit| {
            var buf = std.ArrayList(u8).empty;
            if (hit.doc.docFor(hit.ce.name_span.start, hit.ce.name)) |comment| {
                try buf.appendSlice(self.allocator, comment);
                try buf.appendSlice(self.allocator, "\n\n");
            }
            try buf.appendSlice(self.allocator, "```sx\n");
            try buf.appendSlice(self.allocator, sourceSlice(hit.doc, hit.span) orelse hit.ce.name);
            try buf.appendSlice(self.allocator, "\n```\n\ndeclared by `");
            try buf.appendSlice(self.allocator, hit.doc.path);
            try buf.appendSlice(self.allocator, "`");
            return buf.items;
        }
        // Builtin prefix field (allocator / io) — the ordinary struct-field
        // hover against the Context struct decl.
        return self.formatStructFieldHover(doc, "Context", member);
    }

    /// Slice a document's source at `span` (bounds-checked).
    fn sourceSlice(doc: *const Document, span: sx.ast.Span) ?[]const u8 {
        if (span.start > span.end or span.end > doc.source.len) return null;
        return doc.source[span.start..span.end];
    }

    /// Hover for the bare `context` identifier: the WHOLE assembled Context in
    /// one place — the builtin prefix (from the Context struct decl) plus
    /// every `@context.extend` field, each with its declaring module. The
    /// tooling recovery of the "one visible struct" property the assembled
    /// design trades away in source.
    fn formatContextHover(self: *Server, sema: SemaResult, doc: *const Document) !?[]const u8 {
        self.documents.loadWorkspaceFiles();
        var buf = std.ArrayList(u8).empty;
        try buf.appendSlice(self.allocator, "```sx\ncontext: Context\n```\n\nassembled context fields:\n");
        var any = false;
        if (self.findSelectedDecl(sema, doc, "Context")) |lookup| {
            if (lookup.node.data == .struct_decl) {
                const sd = lookup.node.data.struct_decl;
                for (sd.field_names, 0..) |fname, fi| {
                    const written = if (fi < sd.field_types.len) sd.field_types[fi] else null;
                    const ty_txt: []const u8 = if (written) |ft| sourceSlice(lookup.doc, ft.span) orelse "" else "";
                    try buf.print(self.allocator, "- `{s}: {s}` — `{s}`\n", .{ fname, ty_txt, lookup.doc.path });
                    any = true;
                }
            }
        }
        const hits = collectContextExtendDecls(&self.documents, self.allocator);
        for (hits) |hit| {
            const ty_txt = sourceSlice(hit.doc, hit.ce.type_expr.span) orelse "";
            try buf.print(self.allocator, "- `{s}: {s}` — `{s}`\n", .{ hit.ce.name, ty_txt, hit.doc.path });
            any = true;
        }
        if (!any) return null;
        return buf.items;
    }

    /// Append completion items for every Context field: the builtin prefix
    /// (from the Context struct decl) + all `@context.extend` fields (with
    /// declared type + declaring file as detail).
    fn appendContextFieldCompletions(self: *Server, items: *std.ArrayList(lsp.CompletionItem), sema: SemaResult, doc: *const Document) !void {
        self.documents.loadWorkspaceFiles();
        try self.collectMemberCompletions(items, sema, doc, "Context");
        const hits = collectContextExtendDecls(&self.documents, self.allocator);
        for (hits) |hit| {
            const ty_txt = sourceSlice(hit.doc, hit.ce.type_expr.span) orelse "";
            const detail = try std.fmt.allocPrint(self.allocator, "{s} — {s}", .{ ty_txt, std.fs.path.basename(hit.doc.path) });
            try items.append(self.allocator, .{
                .label = hit.ce.name,
                .kind = @intFromEnum(lsp.CompletionItemKind.Field),
                .detail = detail,
            });
        }
    }

    /// True when `offset` sits inside a `push .{ … }` literal — the backward
    /// scan finds the innermost unmatched `{`, and qualifies it as a push
    /// context literal iff it is a `.{` whose preceding word is `push`.
    fn insidePushLiteral(source: []const u8, offset: u32) bool {
        var depth: i32 = 0;
        var i: usize = @min(offset, source.len);
        while (i > 0) {
            i -= 1;
            const c = source[i];
            if (c == '}') {
                depth += 1;
            } else if (c == '{') {
                if (depth > 0) {
                    depth -= 1;
                    continue;
                }
                if (i == 0 or source[i - 1] != '.') return false;
                var j = i - 1;
                while (j > 0 and std.ascii.isWhitespace(source[j - 1])) j -= 1;
                const kw = "push";
                if (j < kw.len) return false;
                if (!std.mem.eql(u8, source[j - kw.len .. j], kw)) return false;
                return j == kw.len or !isIdentChar(source[j - kw.len - 1]);
            }
        }
        return false;
    }

    /// Resolve qualified name as struct/union method or field, send definition location.
    fn resolveStructMemberDef(self: *Server, id_json: []const u8, sema: SemaResult, doc: *const Document, ns: []const u8, member: []const u8, origin: sx.ast.Span) !bool {
        // Try ns as a type name directly
        if (self.findSelectedDecl(sema, doc, ns)) |lookup| {
            if (try self.sendMemberLocation(id_json, lookup, member, doc, origin)) return true;
        }
        // Try ns as a variable name → resolve to struct type
        if (resolveStructTypeName(sema, doc, ns)) |type_name| {
            if (self.findSelectedDecl(sema, doc, type_name)) |lookup| {
                if (try self.sendMemberLocation(id_json, lookup, member, doc, origin)) return true;
            }
        }
        return false;
    }

    /// Send a go-to-definition response pointing to a span in a document.
    fn sendSpanLocation(self: *Server, id_json: []const u8, target_doc: *const Document, target_span: sx.ast.Span, origin_doc: *const Document, origin_span: sx.ast.Span) !bool {
        const target_range = spanToRange(target_doc.source, target_span);
        const target_uri = try self.fileUri(target_doc.path);
        const src_range = spanToRange(origin_doc.source, origin_span);
        const loc_json = try lsp.locationLinkJson(self.allocator, target_uri, target_range, src_range);
        try self.sendResponse(id_json, loc_json);
        return true;
    }

    /// Find an import by namespace name (falls back to last good imports).
    fn findImportByNs(_: *Server, doc: *const Document, ns_name: []const u8) ?doc_mod.Import {
        const imports_lists = [_][]const doc_mod.Import{ doc.imports, doc.last_good_imports };
        for (&imports_lists) |imports| {
            for (imports) |imp| {
                if (imp.ns) |ns| {
                    if (std.mem.eql(u8, ns, ns_name)) return imp;
                }
            }
        }
        return null;
    }

    pub fn searchFnDeclInDoc(target_doc: *const Document, fn_name: []const u8) ?sx.ast.FnDecl {
        const root = target_doc.root orelse return null;
        if (root.data != .root) return null;
        for (root.data.root.decls) |decl| {
            if (decl.data == .fn_decl and std.mem.eql(u8, decl.data.fn_decl.name, fn_name)) {
                return decl.data.fn_decl;
            }
        }
        return null;
    }

    /// Find a fn_decl by name. Supports dotted names like "ns.func".
    fn findFnDeclByName(self: *Server, doc: *const Document, name: []const u8) ?sx.ast.FnDecl {
        // Check for dotted name (e.g. "std.print")
        if (std.mem.indexOfScalar(u8, name, '.')) |dot_idx| {
            const ns_name = name[0..dot_idx];
            const fn_name = name[dot_idx + 1 ..];

            if (self.findImportByNs(doc, ns_name)) |imp| {
                if (self.documents.get(imp.path)) |imp_doc| {
                    if (searchFnDeclInDoc(imp_doc, fn_name)) |fd| return fd;
                } else {
                    // Directory import: search all documents in the directory
                    const dir_prefix = std.fmt.allocPrint(self.allocator, "{s}/", .{imp.path}) catch null;
                    if (dir_prefix) |prefix| {
                        var it = self.documents.by_path.iterator();
                        while (it.next()) |entry| {
                            if (!std.mem.startsWith(u8, entry.key_ptr.*, prefix)) continue;
                            if (searchFnDeclInDoc(entry.value_ptr.*, fn_name)) |fd| return fd;
                        }
                    }
                }
            }
        }

        // Top-level lookup in current doc
        const root = doc.root orelse return null;
        const func_name = extractLastSegment(name);
        if (root.data == .root) {
            for (root.data.root.decls) |decl| {
                if (decl.data == .fn_decl and std.mem.eql(u8, decl.data.fn_decl.name, func_name)) {
                    return decl.data.fn_decl;
                }
            }
        }

        // Also check imported docs for flat-imported functions
        for (doc.imports) |imp| {
            if (imp.exposure != .plain or imp.ns != null) continue;
            if (self.documents.get(imp.path)) |imp_doc| {
                if (imp_doc.root) |imp_root| {
                    if (imp_root.data == .root) {
                        for (imp_root.data.root.decls) |decl| {
                            if (decl.data == .fn_decl and std.mem.eql(u8, decl.data.fn_decl.name, func_name)) {
                                return decl.data.fn_decl;
                            }
                        }
                    }
                }
            }
        }

        return null;
    }

    /// UFCS completions: free functions whose first param matches the given type.
    fn collectUfcsCompletions(self: *Server, items: *std.ArrayList(lsp.CompletionItem), root: *sx.ast.Node, type_name: []const u8) !void {
        if (root.data != .root) return;
        for (root.data.root.decls) |decl| {
            try self.collectUfcsFromDecl(items, decl, type_name);
        }
    }

    fn collectUfcsFromDecl(self: *Server, items: *std.ArrayList(lsp.CompletionItem), decl: *sx.ast.Node, type_name: []const u8) !void {
        switch (decl.data) {
            .fn_decl => |fd| {
                if (fd.params.len > 0) {
                    const base = extractBaseTypeName(fd.params[0].type_expr) orelse return;
                    if (!std.mem.eql(u8, base, type_name)) return;

                    const detail = try self.formatUfcsDetail(fd.params[1..], fd.return_type);
                    try items.append(self.allocator, .{
                        .label = fd.name,
                        .kind = @intFromEnum(lsp.CompletionItemKind.Method),
                        .detail = detail,
                    });
                }
            },
            .const_decl => |cd| {
                if (cd.value.data == .lambda) {
                    const lam = cd.value.data.lambda;
                    if (lam.params.len > 0) {
                        const base = extractBaseTypeName(lam.params[0].type_expr) orelse return;
                        if (!std.mem.eql(u8, base, type_name)) return;

                        const detail = try self.formatUfcsDetail(lam.params[1..], lam.return_type);
                        try items.append(self.allocator, .{
                            .label = cd.name,
                            .kind = @intFromEnum(lsp.CompletionItemKind.Method),
                            .detail = detail,
                        });
                    }
                }
            },
            else => {},
        }
    }

    fn formatUfcsDetail(self: *Server, params: []const sx.ast.Param, return_type: ?*sx.ast.Node) ![]const u8 {
        var buf = std.ArrayList(u8).empty;
        try buf.append(self.allocator, '(');
        for (params, 0..) |param, pi| {
            if (pi > 0) try buf.appendSlice(self.allocator, ", ");
            try buf.appendSlice(self.allocator, param.name);
            if (param.type_expr.data == .inferred_type) {
                // Inferred type — show name only
            } else if (param.type_expr.data == .type_expr) {
                try buf.appendSlice(self.allocator, ": ");
                try buf.appendSlice(self.allocator, param.type_expr.data.type_expr.name);
            } else {
                try buf.appendSlice(self.allocator, "?");
            }
        }
        try buf.append(self.allocator, ')');
        if (return_type) |rt| {
            try buf.appendSlice(self.allocator, " -> ");
            if (rt.data == .type_expr) {
                try buf.appendSlice(self.allocator, rt.data.type_expr.name);
            }
        }
        return buf.items;
    }

    // ---- Hover helpers ----

    fn formatInstanceFieldHover(self: *Server, instance: *const sx.types.Type.StructInstance, field_name: []const u8) !?[]const u8 {
        for (instance.field_names, instance.field_types) |name, ty| {
            if (std.mem.eql(u8, name, field_name)) return try std.fmt.allocPrint(self.allocator, "```sx\n{s}.{s} : {s}\n```", .{ instance.name, name, try ty.displayName(self.allocator) });
        }
        return null;
    }

    fn formatStructFieldHover(self: *Server, doc: *const Document, obj_name: []const u8, field_name: []const u8) !?[]const u8 {
        const sema = doc.sema orelse return null;
        const struct_name = resolveStructTypeName(sema, doc, obj_name) orelse return null;

        const lookup = self.findSelectedDecl(sema, doc, struct_name) orelse return null;
        if (lookup.node.data != .struct_decl) return null;
        const sd = lookup.node.data.struct_decl;
        const lookup_doc = lookup.doc;

        for (sd.field_names, 0..) |fn_, fi| {
            if (!std.mem.eql(u8, fn_, field_name)) continue;

            var buf = std.ArrayList(u8).empty;

            if (lookup_doc.docFor(sd.field_name_starts[fi], fn_)) |comment| {
                try buf.appendSlice(self.allocator, comment);
                try buf.appendSlice(self.allocator, "\n\n");
            }

            try buf.appendSlice(self.allocator, "```sx\n");
            try buf.appendSlice(self.allocator, struct_name);
            try buf.append(self.allocator, '.');
            try buf.appendSlice(self.allocator, field_name);
            if (fi < sd.field_types.len) if (sd.field_types[fi]) |ft| {
                if (ft.data == .type_expr) {
                    try buf.appendSlice(self.allocator, " : ");
                    try buf.appendSlice(self.allocator, ft.data.type_expr.name);
                }
            };
            try buf.appendSlice(self.allocator, "\n```");
            return buf.items;
        }
        return null;
    }

    fn formatEnumVariantHover(self: *Server, doc: *const Document, variant_name: []const u8) !?[]const u8 {
        const sema = doc.sema orelse return null;

        // Search all enum types for the variant
        for (sema.symbols) |sym| {
            if (sym.kind != .enum_type) continue;

            const lookup = self.findSelectedDecl(sema, doc, sym.name) orelse continue;
            if (lookup.node.data != .enum_decl) continue;
            const ed = lookup.node.data.enum_decl;
            const lookup_doc = lookup.doc;

            for (ed.variant_names, 0..) |v, vi| {
                if (!std.mem.eql(u8, v, variant_name)) continue;

                var buf = std.ArrayList(u8).empty;

                if (lookup_doc.docFor(ed.variant_name_starts[vi], v)) |comment| {
                    try buf.appendSlice(self.allocator, comment);
                    try buf.appendSlice(self.allocator, "\n\n");
                }

                try buf.appendSlice(self.allocator, "```sx\n");
                try buf.appendSlice(self.allocator, sym.name);
                try buf.append(self.allocator, '.');
                try buf.appendSlice(self.allocator, variant_name);
                try buf.appendSlice(self.allocator, "\n```");
                return buf.items;
            }
        }
        return null;
    }

    fn resolveVariableType(sema: SemaResult, var_name: []const u8) ?[]const u8 {
        var i = sema.symbols.len;
        while (i > 0) {
            i -= 1;
            const sym = sema.symbols[i];
            if (!std.mem.eql(u8, sym.name, var_name)) continue;
            if (sym.kind != .variable and sym.kind != .param) continue;
            const ty = sym.ty orelse return null;
            return switch (ty) {
                .struct_type => |name| name,
                else => null,
            };
        }
        return null;
    }

    fn resolveStructTypeName(sema: SemaResult, doc: *const Document, var_name: []const u8) ?[]const u8 {
        _ = doc;
        // A struct type name used directly resolves to itself (lets member
        // helpers take either a variable or a type name, e.g. "Context").
        if (sema.struct_types.contains(var_name)) return var_name;
        var i = sema.symbols.len;
        while (i > 0) {
            i -= 1;
            const sym = sema.symbols[i];
            if (!std.mem.eql(u8, sym.name, var_name)) continue;

            const ty = sym.ty orelse return null;
            // A struct value, or a pointer to one (`*Board`) — return the struct
            // name so the caller can locate the type's declaration.
            if (ty == .struct_type) return ty.struct_type;
            if (ty.isPointer()) return ty.pointer_type.pointee_name;
            return null;
        }
        return null;
    }

    // ---- JSON helpers ----

    fn jsonGet(val: std.json.Value, key: []const u8) ?std.json.Value {
        return switch (val) {
            .object => |obj| obj.get(key),
            else => null,
        };
    }

    fn jsonStr(val: std.json.Value) ?[]const u8 {
        return switch (val) {
            .string => |s| s,
            else => null,
        };
    }

    fn jsonInt(val: std.json.Value) ?i64 {
        return switch (val) {
            .integer => |i| i,
            else => null,
        };
    }

    fn jsonArr(val: std.json.Value) ?[]std.json.Value {
        return switch (val) {
            .array => |a| a.items,
            else => null,
        };
    }

    // ---- Text helpers ----

    fn findSymbolNameAtOffset(symbols: []const sx.sema.Symbol, source: [:0]const u8, offset: u32) ?usize {
        for (symbols, 0..) |sym, i| {
            if (sym.origin != null) continue; // skip imported symbols
            const name_start = sym.def_span.start;
            const name_end = name_start + @as(u32, @intCast(sym.name.len));
            if (offset >= name_start and offset < name_end and name_end <= source.len) {
                if (std.mem.eql(u8, source[name_start..name_end], sym.name)) {
                    return i;
                }
            }
        }
        return null;
    }

    pub fn positionToOffset(source: []const u8, line: u32, character: u32) ?u32 {
        var cur_line: u32 = 0;
        var cur_col: u32 = 0;
        for (source, 0..) |ch, i| {
            if (cur_line == line and cur_col == character) {
                return @intCast(i);
            }
            if (ch == '\n') {
                if (cur_line == line) return @intCast(i);
                cur_line += 1;
                cur_col = 0;
            } else {
                cur_col += 1;
            }
        }
        if (cur_line == line and cur_col == character) {
            return @intCast(source.len);
        }
        return null;
    }

    fn extractDotPrefix(source: []const u8, cursor_offset: u32) ?[]const u8 {
        if (cursor_offset < 2) return null;
        const dot_pos = cursor_offset - 1;
        if (source[dot_pos] != '.') return null;

        var start: u32 = dot_pos;
        while (start > 0) {
            const ch = source[start - 1];
            if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.') {
                start -= 1;
            } else {
                break;
            }
        }

        if (start == dot_pos) return null;
        // An `@` name (`@host`, `@cpu`) keeps its `@`.
        if (start > 0 and source[start - 1] == '@') start -= 1;
        const prefix = source[start..dot_pos];

        var trimmed_start: usize = 0;
        while (trimmed_start < prefix.len and prefix[trimmed_start] == '.') {
            trimmed_start += 1;
        }
        if (trimmed_start == prefix.len) return null;
        return prefix[trimmed_start..];
    }

    fn findCallContext(source: []const u8, cursor_offset: u32) ?struct { name: []const u8, active_param: u32 } {
        if (cursor_offset == 0) return null;

        var depth: i32 = 0;
        var comma_count: u32 = 0;
        var pos: u32 = cursor_offset;

        while (pos > 0) {
            pos -= 1;
            const ch = source[pos];

            if (ch == ')') {
                depth += 1;
            } else if (ch == '(') {
                if (depth == 0) {
                    if (pos == 0) return null;
                    const name_end: u32 = pos;
                    var name_start: u32 = pos;
                    while (name_start > 0) {
                        const nc = source[name_start - 1];
                        if (std.ascii.isAlphanumeric(nc) or nc == '_' or nc == '.') {
                            name_start -= 1;
                        } else {
                            break;
                        }
                    }
                    if (name_start == name_end) return null;
                    var trimmed = name_start;
                    while (trimmed < name_end and source[trimmed] == '.') {
                        trimmed += 1;
                    }
                    if (trimmed == name_end) return null;
                    return .{
                        .name = source[trimmed..name_end],
                        .active_param = comma_count,
                    };
                }
                depth -= 1;
            } else if (ch == ',' and depth == 0) {
                comma_count += 1;
            }
        }

        return null;
    }

    fn extractLastSegment(name: []const u8) []const u8 {
        var i = name.len;
        while (i > 0) {
            i -= 1;
            if (name[i] == '.') {
                return name[i + 1 ..];
            }
        }
        return name;
    }

    pub fn extractIdentAtOffset(source: []const u8, offset: u32) ?[]const u8 {
        if (offset >= source.len) return null;
        var start: u32 = offset;
        while (start > 0 and isIdentChar(source[start - 1])) {
            start -= 1;
        }
        var end: u32 = offset;
        while (end < source.len and isIdentChar(source[end])) {
            end += 1;
        }
        if (start == end) return null;
        return source[start..end];
    }

    fn isIdentChar(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
    }

    pub fn findImportPathAtOffset(source: []const u8, offset: u32) ?[]const u8 {
        if (offset >= source.len) return null;

        var qstart: u32 = offset;
        while (qstart > 0 and source[qstart] != '"') : (qstart -= 1) {}
        if (source[qstart] != '"') return null;

        const qend: u32 = if (offset < source.len and source[offset] == '"')
            offset
        else blk: {
            var e = offset;
            while (e < source.len and source[e] != '"' and source[e] != '\n') : (e += 1) {}
            if (e >= source.len or source[e] != '"') return null;
            break :blk e;
        };

        if (qstart == qend) return null;

        var scan = qstart;
        while (scan > 0 and (source[scan - 1] == ' ' or source[scan - 1] == '\t')) : (scan -= 1) {}
        const kw = "@import";
        if (scan < kw.len) return null;
        if (!std.mem.eql(u8, source[scan - kw.len .. scan], kw)) return null;

        return source[qstart + 1 .. qend];
    }

    pub const QualifiedName = struct { ns: []const u8, member: []const u8, full_start: u32, full_end: u32 };

    /// The origin (underline) span for a definition triggered inside a
    /// qualified name: exactly the member part when the cursor sits on it,
    /// null when the cursor is on the receiver/namespace part — the caller
    /// then falls through to bare-identifier resolution so `BitWriter` in
    /// `BitWriter.init` goes to the struct, not the method.
    pub fn qualifiedMemberOrigin(qn: QualifiedName, offset: u32) ?sx.ast.Span {
        const member_start = qn.full_end - @as(u32, @intCast(qn.member.len));
        if (offset < member_start) return null;
        return .{ .start = member_start, .end = qn.full_end };
    }

    pub fn extractQualifiedName(source: []const u8, offset: u32) ?QualifiedName {
        if (offset >= source.len) return null;

        var end: u32 = offset;
        while (end < source.len and isIdentChar(source[end])) end += 1;
        var start: u32 = offset;
        while (start > 0 and isIdentChar(source[start - 1])) start -= 1;

        if (start == end) return null;

        if (start >= 2 and source[start - 1] == '.') {
            var ns_start: u32 = start - 1;
            while (ns_start > 0 and isIdentChar(source[ns_start - 1])) ns_start -= 1;
            if (ns_start < start - 1) {
                return .{
                    .ns = source[ns_start .. start - 1],
                    .member = source[start..end],
                    .full_start = ns_start,
                    .full_end = end,
                };
            }
        }

        if (end < source.len and source[end] == '.') {
            var member_end: u32 = end + 1;
            while (member_end < source.len and isIdentChar(source[member_end])) member_end += 1;
            if (member_end > end + 1) {
                return .{
                    .ns = source[start..end],
                    .member = source[end + 1 .. member_end],
                    .full_start = start,
                    .full_end = member_end,
                };
            }
        }

        return null;
    }

    pub fn findSymbolByName(symbols: []const sx.sema.Symbol, name: []const u8) ?usize {
        var i = symbols.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, symbols[i].name, name)) {
                return i;
            }
        }
        return null;
    }

    fn uriToFilePath(uri: []const u8) ?[]const u8 {
        if (std.mem.startsWith(u8, uri, "file://")) {
            return uri[7..];
        }
        return null;
    }

    /// Build a `file://` URI from a document path. Import resolution keys
    /// documents by CWD-RELATIVE paths (`canonicalizePath` — the compiler's
    /// diagnostic-spelling contract), and a relative path in a `file://` URI
    /// is unopenable (the editor reads `file://modules/…` as an authority +
    /// absolute path and lands on a nonexistent file). Every outgoing URI
    /// must route through here so relative paths absolutize against the
    /// server's CWD first.
    fn fileUri(self: *Server, path: []const u8) ![]const u8 {
        if (path.len > 0 and path[0] == '/') {
            return std.fmt.allocPrint(self.allocator, "file://{s}", .{path});
        }
        if (sx.imports.processCwd()) |cwd| {
            return std.fmt.allocPrint(self.allocator, "file://{s}/{s}", .{ cwd, path });
        }
        return std.fmt.allocPrint(self.allocator, "file://{s}", .{path});
    }

    fn spanToRange(source: [:0]const u8, span: sx.ast.Span) lsp.Range {
        const clamped_start = @min(span.start, @as(u32, @intCast(source.len)));
        const clamped_end = @min(span.end, @as(u32, @intCast(source.len)));
        const start = sx.errors.SourceLoc.compute(source, clamped_start);
        const end = sx.errors.SourceLoc.compute(source, clamped_end);
        return .{
            .start = .{ .line = start.line - 1, .character = start.col - 1 },
            .end = .{ .line = end.line - 1, .character = end.col - 1 },
        };
    }

    fn extractBaseTypeName(type_node: *sx.ast.Node) ?[]const u8 {
        return switch (type_node.data) {
            .type_expr => |te| te.name,
            .pointer_type_expr => |pte| extractBaseTypeName(pte.pointee_type),
            .parameterized_type_expr => |pte| pte.name,
            else => null,
        };
    }

    fn findDeclByName(root: *sx.ast.Node, name: []const u8) ?*sx.ast.Node {
        if (root.data != .root) return null;
        for (root.data.root.decls) |decl| {
            if (decl.data.declName()) |dn| {
                if (std.mem.eql(u8, dn, name)) return decl;
            }
        }
        return null;
    }

    fn appendType(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), node: *const sx.ast.Node) !void {
        var aw: std.Io.Writer.Allocating = .fromArrayList(allocator, buf);
        defer buf.* = aw.toArrayList();
        try sx.print.printNode(node, &aw.writer);
    }

    fn formatDeclHover(allocator: std.mem.Allocator, decl: *sx.ast.Node, doc: *const Document) ![]const u8 {
        var buf = std.ArrayList(u8).empty;

        if (decl.data.declName()) |dn| {
            if (doc.docFor(decl.span.start, dn)) |comment| {
                try buf.appendSlice(allocator, comment);
                try buf.appendSlice(allocator, "\n\n");
            }
        }

        try buf.appendSlice(allocator, "```sx\n");

        switch (decl.data) {
            .fn_decl => |fd| {
                try buf.appendSlice(allocator, fd.name);
                try buf.appendSlice(allocator, " :: (");
                for (fd.params, 0..) |param, pi| {
                    if (pi > 0) try buf.appendSlice(allocator, ", ");
                    try buf.appendSlice(allocator, param.name);
                    if (param.type_expr.data != .inferred_type) {
                        try buf.appendSlice(allocator, ": ");
                        try appendType(allocator, &buf, param.type_expr);
                    }
                }
                try buf.append(allocator, ')');
                if (fd.return_type) |rt| {
                    try buf.appendSlice(allocator, " -> ");
                    try appendType(allocator, &buf, rt);
                }
            },
            .enum_decl => |ed| {
                try buf.appendSlice(allocator, ed.name);
                if (ed.is_flags) {
                    try buf.appendSlice(allocator, " :: enum flags ");
                } else {
                    try buf.appendSlice(allocator, " :: enum ");
                }
                if (ed.backing_type) |bt| {
                    if (bt.data == .struct_decl) {
                        const sd = bt.data.struct_decl;
                        try buf.appendSlice(allocator, "struct { ");
                        for (sd.field_names, 0..) |fn_, fi| {
                            if (fi > 0) try buf.appendSlice(allocator, "; ");
                            try buf.appendSlice(allocator, fn_);
                            try buf.appendSlice(allocator, ": ");
                            if (fi < sd.field_types.len) if (sd.field_types[fi]) |ft| {
                                try appendType(allocator, &buf, ft);
                            };
                        }
                        try buf.appendSlice(allocator, " } ");
                    } else {
                        try appendType(allocator, &buf, bt);
                        try buf.appendSlice(allocator, " ");
                    }
                }
                try buf.appendSlice(allocator, "{ ");
                for (ed.variant_names, 0..) |v, i| {
                    if (i > 0) try buf.appendSlice(allocator, ", ");
                    try buf.append(allocator, '.');
                    try buf.appendSlice(allocator, v);
                }
                try buf.appendSlice(allocator, " }");
            },
            .struct_decl => |sd| {
                try buf.appendSlice(allocator, sd.name);
                try buf.appendSlice(allocator, " :: struct { ");
                for (sd.field_names, 0..) |fn_, fi| {
                    if (fi > 0) try buf.appendSlice(allocator, ", ");
                    try buf.appendSlice(allocator, fn_);
                    if (fi < sd.field_types.len) if (sd.field_types[fi]) |ft| {
                        try buf.appendSlice(allocator, ": ");
                        try appendType(allocator, &buf, ft);
                    };
                }
                try buf.appendSlice(allocator, " }");
            },
            .union_decl => |ud| {
                try buf.appendSlice(allocator, ud.name);
                try buf.appendSlice(allocator, " :: union { ");
                for (ud.field_names, 0..) |fn_name, i| {
                    if (i > 0) try buf.appendSlice(allocator, ", ");
                    // Anonymous struct fields: show as "struct { ... }"
                    if (std.mem.startsWith(u8, fn_name, "__anon_")) {
                        if (i < ud.field_types.len and ud.field_types[i].data == .type_expr) {
                            try buf.appendSlice(allocator, ud.field_types[i].data.type_expr.name);
                        } else {
                            try buf.appendSlice(allocator, "struct { ... }");
                        }
                    } else {
                        try buf.appendSlice(allocator, fn_name);
                        if (i < ud.field_types.len) {
                            try buf.appendSlice(allocator, ": ");
                            try appendType(allocator, &buf, ud.field_types[i]);
                        }
                    }
                }
                try buf.appendSlice(allocator, " }");
            },
            .protocol_decl => |pd| {
                try buf.appendSlice(allocator, pd.name);
                try buf.appendSlice(allocator, if (pd.kind == .constraint) " :: constraint { " else " :: interface { ");
                for (pd.methods, 0..) |method, mi| {
                    if (mi > 0) try buf.appendSlice(allocator, " ");
                    try buf.appendSlice(allocator, method.name);
                    try buf.appendSlice(allocator, " :: (");
                    for (method.param_names, 0..) |pname, pi| {
                        if (pi > 0) try buf.appendSlice(allocator, ", ");
                        try buf.appendSlice(allocator, pname);
                        if (pi < method.params.len) {
                            try buf.appendSlice(allocator, ": ");
                            try appendType(allocator, &buf, method.params[pi]);
                        }
                    }
                    try buf.append(allocator, ')');
                    if (method.return_type) |rt| {
                        try buf.appendSlice(allocator, " -> ");
                        try appendType(allocator, &buf, rt);
                    }
                    try buf.appendSlice(allocator, ";");
                }
                try buf.appendSlice(allocator, " }");
            },
            .impl_block => |ib| {
                try buf.appendSlice(allocator, "impl ");
                try buf.appendSlice(allocator, ib.protocol_name);
                try buf.appendSlice(allocator, " for ");
                try buf.appendSlice(allocator, ib.target_type);
            },
            .const_decl => |cd| {
                try buf.appendSlice(allocator, cd.name);
                try buf.appendSlice(allocator, " :: ");
                if (cd.type_annotation) |ta| {
                    try appendType(allocator, &buf, ta);
                }
            },
            .var_decl => |vd| {
                try buf.appendSlice(allocator, vd.name);
                if (vd.type_annotation) |ta| {
                    try buf.appendSlice(allocator, " : ");
                    try appendType(allocator, &buf, ta);
                }
            },
            else => {
                try buf.appendSlice(allocator, "(declaration)");
            },
        }

        try buf.appendSlice(allocator, "\n```");
        return buf.items;
    }

    fn formatSymbolHover(allocator: std.mem.Allocator, sym: sx.sema.Symbol, doc: *const Document) ![]const u8 {
        if (doc.root) |root| {
            if (sym.def_span.start < doc.source.len) {
                if (sx.sema.findNodeAtOffset(root, sym.def_span.start)) |node| {
                    if (node.data.declName()) |dn| {
                        if (std.mem.eql(u8, dn, sym.name)) {
                            return try formatDeclHover(allocator, node, doc);
                        }
                    }
                }
            }

            if (findDeclByName(root, sym.name)) |decl| {
                return try formatDeclHover(allocator, decl, doc);
            }
        }

        // Last resort: simple format
        var buf = std.ArrayList(u8).empty;

        if (doc.root != null) {
            if (doc.docFor(sym.def_span.start, sym.name)) |comment| {
                try buf.appendSlice(allocator, comment);
                try buf.appendSlice(allocator, "\n\n");
            }
        }

        try buf.appendSlice(allocator, "```sx\n");

        switch (sym.kind) {
            .function => {
                try buf.appendSlice(allocator, sym.name);
                try buf.appendSlice(allocator, " :: (...)");
                if (sym.ty) |ty| {
                    try buf.appendSlice(allocator, " -> ");
                    const type_name = try ty.displayName(allocator);
                    try buf.appendSlice(allocator, type_name);
                }
            },
            .variable => {
                try buf.appendSlice(allocator, sym.name);
                if (sym.ty) |ty| {
                    try buf.appendSlice(allocator, " : ");
                    const type_name = try ty.displayName(allocator);
                    try buf.appendSlice(allocator, type_name);
                }
            },
            .constant => {
                try buf.appendSlice(allocator, sym.name);
                try buf.appendSlice(allocator, " :: ");
                if (sym.ty) |ty| {
                    const type_name = try ty.displayName(allocator);
                    try buf.appendSlice(allocator, type_name);
                } else {
                    try buf.appendSlice(allocator, "(constant)");
                }
            },
            .param => {
                try buf.appendSlice(allocator, sym.name);
                if (sym.ty) |ty| {
                    try buf.appendSlice(allocator, " : ");
                    const type_name = try ty.displayName(allocator);
                    try buf.appendSlice(allocator, type_name);
                }
            },
            .enum_type => {
                try buf.appendSlice(allocator, sym.name);
                try buf.appendSlice(allocator, " :: enum { ... }");
            },
            .struct_type => {
                try buf.appendSlice(allocator, sym.name);
                try buf.appendSlice(allocator, " :: struct { ... }");
            },
            .constraint_type => {
                try buf.appendSlice(allocator, sym.name);
                try buf.appendSlice(allocator, " :: constraint { ... }");
            },
            .interface_type => {
                try buf.appendSlice(allocator, sym.name);
                try buf.appendSlice(allocator, " :: interface { ... }");
            },
            .type_alias => {
                try buf.appendSlice(allocator, sym.name);
                try buf.appendSlice(allocator, " :: (type)");
            },
            .namespace => {
                try buf.appendSlice(allocator, sym.name);
                try buf.appendSlice(allocator, " :: (namespace)");
            },
        }

        try buf.appendSlice(allocator, "\n```");
        return buf.items;
    }
};

test "findMatchSubjectText: simple identifier" {
    const source = "match event {\n    case .";
    const result = Server.findMatchSubjectText(source, @intCast(source.len));
    try std.testing.expectEqualStrings("event", result.?);
}

test "findMatchSubjectText: field access" {
    const source = "match e.key {\n    case .";
    const result = Server.findMatchSubjectText(source, @intCast(source.len));
    try std.testing.expectEqualStrings("e.key", result.?);
}

test "findMatchSubjectText: nested braces" {
    const source = "match event {\n    case .quit: { do_something(); }\n    case .";
    const result = Server.findMatchSubjectText(source, @intCast(source.len));
    try std.testing.expectEqualStrings("event", result.?);
}

test "findMatchSubjectText: no match context" {
    const source = "while true {\n    case .";
    const result = Server.findMatchSubjectText(source, @intCast(source.len));
    try std.testing.expect(result == null);
}

test "findCaptureVariant: simple capture" {
    const source = "case .key_down: |e| {\n    e.";
    const result = Server.findCaptureVariant(source, @intCast(source.len), "e");
    try std.testing.expectEqualStrings("key_down", result.?);
}

test "findCaptureVariant: different name" {
    const source = "case .mouse_motion: |evt| {\n    evt.";
    const result = Server.findCaptureVariant(source, @intCast(source.len), "evt");
    try std.testing.expectEqualStrings("mouse_motion", result.?);
}

test "findCaptureVariant: no capture" {
    const source = "case .quit: running = false;\n    e.";
    const result = Server.findCaptureVariant(source, @intCast(source.len), "e");
    try std.testing.expect(result == null);
}

test "extractQualifiedName: namespace.member at member offset" {
    const source = "pkg.mul(3, 4)";
    // offset inside "mul" (index 4)
    const result = Server.extractQualifiedName(source, 4);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("pkg", result.?.ns);
    try std.testing.expectEqualStrings("mul", result.?.member);
}

test "extractQualifiedName: namespace.member at namespace offset" {
    const source = "pkg.mul(3, 4)";
    // offset inside "pkg" (index 1)
    const result = Server.extractQualifiedName(source, 1);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("pkg", result.?.ns);
    try std.testing.expectEqualStrings("mul", result.?.member);
}

test "extractQualifiedName: bare identifier returns null" {
    const source = "hello(42)";
    const result = Server.extractQualifiedName(source, 2);
    try std.testing.expect(result == null);
}

test "extractQualifiedName: chained a.b.c at c offset" {
    const source = "a.b.c(1)";
    // offset inside "c" (index 4)
    const result = Server.extractQualifiedName(source, 4);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("b", result.?.ns);
    try std.testing.expectEqualStrings("c", result.?.member);
}

// The definition origin (the editor's cmd-hover underline) for a qualified
// name covers ONLY the member, never the whole `Receiver.member` expression.
test "qualifiedMemberOrigin: member offset underlines just the member" {
    const source = "writer := BitWriter.init(alloc);";
    const init_off: u32 = @intCast(std.mem.indexOf(u8, source, "init").?);
    const qn = Server.extractQualifiedName(source, init_off + 2).?;
    const origin = Server.qualifiedMemberOrigin(qn, init_off + 2) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(init_off, origin.start);
    try std.testing.expectEqual(init_off + @as(u32, "init".len), origin.end);
}

// Cursor on the receiver part → null, so definition falls through to
// bare-identifier resolution (the receiver itself), not the member.
test "qualifiedMemberOrigin: receiver offset falls through" {
    const source = "writer := BitWriter.init(alloc);";
    const bw_off: u32 = @intCast(std.mem.indexOf(u8, source, "BitWriter").?);
    const qn = Server.extractQualifiedName(source, bw_off + 3).?;
    try std.testing.expect(Server.qualifiedMemberOrigin(qn, bw_off + 3) == null);
}

test "positionToOffset: line 0 char 0" {
    const source = "hello\nworld\n";
    const result = Server.positionToOffset(source, 0, 0);
    try std.testing.expectEqual(@as(u32, 0), result.?);
}

test "positionToOffset: line 1 char 0" {
    const source = "hello\nworld\n";
    const result = Server.positionToOffset(source, 1, 0);
    try std.testing.expectEqual(@as(u32, 6), result.?);
}

test "positionToOffset: line 0 char 3" {
    const source = "hello\nworld\n";
    const result = Server.positionToOffset(source, 0, 3);
    try std.testing.expectEqual(@as(u32, 3), result.?);
}

test "extractIdentAtOffset: middle of identifier" {
    const source = "foo bar baz";
    const result = Server.extractIdentAtOffset(source, 5);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("bar", result.?);
}

test "extractIdentAtOffset: at end of identifier scans back" {
    // Cursor just past "foo" (on the space) resolves the word to its left.
    const source = "foo bar";
    const result = Server.extractIdentAtOffset(source, 3);
    try std.testing.expectEqualStrings("foo", result.?);
}

test "extractIdentAtOffset: surrounded by whitespace returns null" {
    const source = "a  b";
    const result = Server.extractIdentAtOffset(source, 2);
    try std.testing.expect(result == null);
}

test "findSymbolByName: finds existing symbol" {
    const symbols = [_]sx.sema.Symbol{
        .{ .name = "add", .kind = .function, .ty = null, .def_span = .{ .start = 0, .end = 3 }, .scope_depth = 0 },
        .{ .name = "mul", .kind = .function, .ty = null, .def_span = .{ .start = 10, .end = 13 }, .scope_depth = 0 },
    };
    const result = Server.findSymbolByName(&symbols, "mul");
    try std.testing.expectEqual(@as(usize, 1), result.?);
}

test "findSymbolByName: returns null for missing" {
    const symbols = [_]sx.sema.Symbol{
        .{ .name = "add", .kind = .function, .ty = null, .def_span = .{ .start = 0, .end = 3 }, .scope_depth = 0 },
    };
    const result = Server.findSymbolByName(&symbols, "sub");
    try std.testing.expect(result == null);
}

test "findImportPathAtOffset: inside import string" {
    const source = "@import \"modules/std.sx\";";
    // offset inside the string (index 10)
    const result = Server.findImportPathAtOffset(source, 10);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("modules/std.sx", result.?);
}

test "findImportPathAtOffset: outside import returns null" {
    const source = "x := 42;";
    const result = Server.findImportPathAtOffset(source, 2);
    try std.testing.expect(result == null);
}

// ---- Document analysis pipeline tests ----

test "analyzeDocument: parse and sema basic function" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 = "add :: (a: i32, b: i32) -> i32 { a + b; }";
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    const sema = doc.sema orelse return error.SkipZigTest;
    // Should have "add" as a function symbol
    try std.testing.expect(Server.findSymbolByName(sema.symbols, "add") != null);
    const idx = Server.findSymbolByName(sema.symbols, "add").?;
    try std.testing.expectEqual(sx.sema.SymbolKind.function, sema.symbols[idx].kind);
}

test "analyzeDocument: flat import pre-registers symbols" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);

    // Pre-load the imported module
    const lib_src: [:0]const u8 = "mul :: (a: i32, b: i32) -> i32 { a * b; }";
    const lib_doc = try store.openOrUpdate("lib.sx", lib_src, 1);
    try store.analyzeDocument(lib_doc);

    // Load main file with flat import
    const main_src: [:0]const u8 =
        \\@import "lib.sx";
        \\main :: () -> i32 { mul(3, 4); }
    ;
    const main_doc = try store.openOrUpdate("main.sx", main_src, 1);
    try store.analyzeDocument(main_doc);

    const sema = main_doc.sema orelse return error.SkipZigTest;
    // "mul" should be pre-registered from flat import
    try std.testing.expect(Server.findSymbolByName(sema.symbols, "mul") != null);
    // "main" should be defined locally
    try std.testing.expect(Server.findSymbolByName(sema.symbols, "main") != null);
}

test "analyzeDocument: namespaced import registers namespace symbol" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);

    // Pre-load the imported module
    const lib_src: [:0]const u8 = "add :: (a: i32, b: i32) -> i32 { a + b; }";
    const lib_doc = try store.openOrUpdate("lib.sx", lib_src, 1);
    try store.analyzeDocument(lib_doc);

    // Load main file with namespaced import
    const main_src: [:0]const u8 =
        \\pkg :: @import "lib.sx";
        \\main :: () -> i32 { pkg.add(3, 4); }
    ;
    const main_doc = try store.openOrUpdate("main.sx", main_src, 1);
    try store.analyzeDocument(main_doc);

    const sema = main_doc.sema orelse return error.SkipZigTest;
    // "pkg" should be a namespace symbol
    try std.testing.expect(Server.findSymbolByName(sema.symbols, "pkg") != null);
    const idx = Server.findSymbolByName(sema.symbols, "pkg").?;
    try std.testing.expectEqual(sx.sema.SymbolKind.namespace, sema.symbols[idx].kind);
}

test "analyzeDocument: namespace signature selects its declaration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);

    const lib_src: [:0]const u8 = "add :: (a: i32, b: i32) -> i32 { a + b; }";
    const lib_doc = try store.openOrUpdate("lib.sx", lib_src, 1);
    try store.analyzeDocument(lib_doc);

    const main_src: [:0]const u8 =
        \\pkg :: @import "lib.sx";
        \\main :: () -> i32 { pkg.add(1, 2); }
    ;
    const main_doc = try store.openOrUpdate("main.sx", main_src, 1);
    try store.analyzeDocument(main_doc);

    const sema = main_doc.sema orelse return error.SkipZigTest;
    try std.testing.expect(sema.fn_signatures.contains("pkg.add"));
}

test "analyzeDocument: for-loop capture variables are registered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);

    const src: [:0]const u8 =
        \\main :: () {
        \\    arr : [3]i32 = ---;
        \\    for it, ix in arr, 0.. {
        \\        x := it + ix;
        \\    }
        \\}
    ;
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    const sema = doc.sema orelse return error.SkipZigTest;
    // Capture variables should be registered — "it" and "ix" should not produce unresolved errors
    try std.testing.expect(Server.findSymbolByName(sema.symbols, "it") != null);
    try std.testing.expect(Server.findSymbolByName(sema.symbols, "ix") != null);
    // "x" should also be registered
    try std.testing.expect(Server.findSymbolByName(sema.symbols, "x") != null);
}

test "analyzeDocument: for-loop with underscore capture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);

    const src: [:0]const u8 =
        \\main :: () {
        \\    arr : [3]i32 = ---;
        \\    for _, ix in arr, 0.. {
        \\        x := ix;
        \\    }
        \\}
    ;
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    const sema = doc.sema orelse return error.SkipZigTest;
    // "_" should NOT be registered as a symbol
    try std.testing.expect(Server.findSymbolByName(sema.symbols, "_") == null);
    // "ix" should be registered
    try std.testing.expect(Server.findSymbolByName(sema.symbols, "ix") != null);
}

test "analyzeDocument: for-loop value-only capture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);

    const src: [:0]const u8 =
        \\main :: () {
        \\    arr : [3]i32 = ---;
        \\    for val in arr {
        \\        x := val;
        \\    }
        \\}
    ;
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    const sema = doc.sema orelse return error.SkipZigTest;
    // "val" should be registered
    try std.testing.expect(Server.findSymbolByName(sema.symbols, "val") != null);
}

/// A real std.Io for the document-store tests. Import resolution touches the
/// filesystem (to probe candidate paths), so a working io is required; the
/// pre-loaded `by_path` entries win over disk, so the probes harmlessly miss.
/// Process-lifetime and intentionally never deinitialised.
var g_test_threaded: ?std.Io.Threaded = null;
fn test_io() std.Io {
    if (g_test_threaded == null) {
        g_test_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    }
    return g_test_threaded.?.io();
}

test "lsp/references: a field's uses are found across documents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);

    const lib_src: [:0]const u8 = "Move :: struct { flag: i64; }";
    const lib_doc = try store.openOrUpdate("lib.sx", lib_src, 1);
    try store.analyzeDocument(lib_doc);

    const main_src: [:0]const u8 =
        \\@import "lib.sx";
        \\use :: (m: *Move) -> i64 { m.flag; }
    ;
    const main_doc = try store.openOrUpdate("main.sx", main_src, 1);
    try store.analyzeDocument(main_doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };

    // Cursor on the `flag` field definition in lib.sx.
    const flag_off: u32 = @intCast(std.mem.indexOf(u8, lib_src, "flag").?);
    const payload = try server.referencesPayload(lib_doc, &lib_doc.sema.?, flag_off, true);

    // The definition (lib.sx) plus the one use (main.sx) — even though main.sx
    // is a different document that only learns `Move` through the import.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, payload, "\"uri\""));
    try std.testing.expect(std.mem.indexOf(u8, payload, "lib.sx") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "main.sx") != null);
}

test "lsp/references: excluding the declaration drops the definition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 = "Move :: struct { flag: i64; } use :: (m: *Move) -> i64 { m.flag; }";
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };
    const flag_off: u32 = @intCast(std.mem.indexOf(u8, src, "flag").?);

    const with_decl = try server.referencesPayload(doc, &doc.sema.?, flag_off, true);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, with_decl, "\"uri\""));
    const without_decl = try server.referencesPayload(doc, &doc.sema.?, flag_off, false);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, without_decl, "\"uri\""));
}

test "lsp/definition: cursor on a member declaration resolves to itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 = "Move :: struct { flag: i64; }";
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);
    const sema = doc.sema orelse return error.SkipZigTest;

    // On the `flag` field declaration → resolves to itself (so the editor
    // offers references on a definition-click instead of doing nothing).
    const flag_off: u32 = @intCast(std.mem.indexOf(u8, src, "flag").?);
    const span = Server.selfMemberDefAt(&sema, flag_off) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(flag_off, span.start);

    // On the struct name (not a member declaration) → null, so normal
    // resolution still runs.
    try std.testing.expect(Server.selfMemberDefAt(&sema, 0) == null);
}

test "lsp/definition: a field accessed under an index lands on the field's name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const doc = try store.openOrUpdate("main.sx",
        \\Log :: struct { seq: [8]i64; n: i64; }
        \\rec :: (l: *Log, v: i64) { l.seq[l.n] = v; }
    , 1);
    try store.analyzeDocument(doc);
    const result = try requestAt(alloc, store, doc, "definition", @intCast(std.mem.indexOf(u8, doc.source, "l.seq").? + 2));
    const target = try std.json.parseFromValueLeaky(lsp.Range, alloc, result.array.items[0].object.get("targetSelectionRange").?, .{});
    const name: u32 = @intCast(std.mem.indexOf(u8, doc.source, "seq").?);
    try std.testing.expectEqualDeep(Server.spanToRange(doc.source, .{ .start = name, .end = name + 3 }), target);
}

test "lsp/inlayHint: a for-loop capture in a struct method shows its element type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const lib_src: [:0]const u8 =
        \\Move :: struct { flag: i64; }
        \\List :: struct ($T: Type) { items: [*]T = null; len: i64 = 0; }
    ;
    const lib_doc = try store.openOrUpdate("lib.sx", lib_src, 1);
    try store.analyzeDocument(lib_doc);

    const main_src: [:0]const u8 =
        \\@import "lib.sx";
        \\Game :: struct {
        \\    legal: List(Move);
        \\    scan :: (self: *Game) {
        \\        for m in self.legal { x := m.flag; }
        \\    }
        \\}
    ;
    const main_doc = try store.openOrUpdate("main.sx", main_src, 1);
    try store.analyzeDocument(main_doc);

    const sema = main_doc.sema orelse return error.SkipZigTest;
    var hints = std.ArrayList(lsp.InlayHint).empty;
    Server.collectInlayHints(alloc, main_doc.root.?, sema.symbols, sema.fn_signatures, main_doc.source, &hints);

    // The capture `m` iterates `List(Move)`, so it is hinted `: Move` — which
    // requires descending into struct method bodies and resolving the element.
    var found_move = false;
    for (hints.items) |h| {
        if (std.mem.indexOf(u8, h.label, "Move") != null) found_move = true;
    }
    try std.testing.expect(found_move);
}

test "lsp/inlayHint: a for-loop capture that writes its type gets no hint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const lib_src: [:0]const u8 =
        \\Move :: struct { flag: i64; }
        \\List :: struct ($T: Type) { items: [*]T = null; len: i64 = 0; }
    ;
    const lib_doc = try store.openOrUpdate("lib.sx", lib_src, 1);
    try store.analyzeDocument(lib_doc);

    const main_src: [:0]const u8 =
        \\@import "lib.sx";
        \\Game :: struct {
        \\    legal: List(Move);
        \\    scan :: (self: *Game) {
        \\        for m: Move in self.legal { x := m.flag; }
        \\    }
        \\}
    ;
    const main_doc = try store.openOrUpdate("main.sx", main_src, 1);
    try store.analyzeDocument(main_doc);

    const sema = main_doc.sema orelse return error.NoSema;
    const root = main_doc.root orelse return error.NoRoot;

    const Walk = struct {
        fn hasAnnotatedCapture(node: *const sx.ast.Node, name: []const u8) bool {
            switch (node.data) {
                .root => |r| {
                    for (r.decls) |d| if (hasAnnotatedCapture(d, name)) return true;
                },
                .block => |b| {
                    for (b.stmts) |s| if (hasAnnotatedCapture(s, name)) return true;
                },
                .fn_decl => |fd| return hasAnnotatedCapture(fd.body, name),
                .const_decl => |cd| return hasAnnotatedCapture(cd.value, name),
                .struct_decl => |sd| {
                    for (sd.methods) |m| if (hasAnnotatedCapture(m, name)) return true;
                },
                .for_expr => |fe| {
                    for (fe.captures) |cap| {
                        if (std.mem.eql(u8, cap.name, name) and cap.type_annotation != null) return true;
                    }
                    return hasAnnotatedCapture(fe.body, name);
                },
                else => {},
            }
            return false;
        }
    };
    try std.testing.expect(Walk.hasAnnotatedCapture(root, "m"));

    var hints = std.ArrayList(lsp.InlayHint).empty;
    Server.collectInlayHints(alloc, root, sema.symbols, sema.fn_signatures, main_doc.source, &hints);

    for (hints.items) |h| {
        try std.testing.expect(std.mem.indexOf(u8, h.label, "Move") == null);
    }
}

test "lsp/workspace: loadWorkspaceFiles analyses .sx files that were never opened" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = test_io();

    const dir = try std.fmt.allocPrint(alloc, ".sx-tmp/lsp-ws-test-{d}", .{std.c.getpid()});
    std.Io.Dir.createDirPath(.cwd(), io, dir) catch {};
    defer std.Io.Dir.deleteTree(.cwd(), io, dir) catch {};
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/a.sx", .{dir}), .data = "Foo :: struct { x: i64; }" });
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/b.sx", .{dir}), .data = "Bar :: struct { y: i64; }" });

    var store = doc_mod.DocumentStore.init(alloc, io, &.{}, alloc);
    store.root_path = dir;
    store.loadWorkspaceFiles();

    // Both files are loaded and analysed without any didOpen — this is what
    // makes find-references work when the using files aren't open in the editor.
    const a = store.get(try std.fmt.allocPrint(alloc, "{s}/a.sx", .{dir})) orelse return error.TestUnexpectedResult;
    const b = store.get(try std.fmt.allocPrint(alloc, "{s}/b.sx", .{dir})) orelse return error.TestUnexpectedResult;
    try std.testing.expect(a.sema != null);
    try std.testing.expect(b.sema != null);
}

test "lsp/didOpen: the document keeps its text after the message's memory is unmapped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var message = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer message.deinit();

    var server = Server{ .allocator = message.allocator(), .documents = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc), .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };
    const open =
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file://main.sx","languageId":"sx","version":1,"text":"answer :: () -> i64 { 42 }"}}}
    ;
    try std.testing.expect(server.handleMessage(try message.allocator().dupe(u8, open)));
    _ = message.reset(.free_all);

    const doc = server.documents.get("main.sx").?;
    try std.testing.expectEqualStrings("answer :: () -> i64 { 42 }", doc.source);
    try std.testing.expectEqualStrings("answer", doc.sema.?.selection.select("answer").?.info().name);
}

test "lsp/project: contextual literals select routing from index-named target slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = test_io();
    var store = doc_mod.DocumentStore.init(alloc, io, &.{}, alloc);
    _ = try store.openOrUpdate("literal-routing.sx",
        \\main :: () {
        \\    p: struct { x: i64; y: i64; } = .{1, 2};
        \\    m := .{k = 5, 7};
        \\    m = .{k = 6, 8};
        \\    bad: struct { x: i64; y: i64; } = .{y = 2, 1};
        \\}
    , 1);
    var server = Server{
        .allocator = alloc,
        .documents = store,
        .transport = undefined,
        .io = io,
        .project_diag_uris = std.StringHashMap(void).init(alloc),
    };
    const diagnostics = server.collectProjectDiagnostics("literal-routing.sx");
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try std.testing.expectEqualStrings("unnamed contribution after a named field", diagnostics[0].message);
    try std.testing.expectEqual(@as(u32, 4), diagnostics[0].range.start.line);
}

test "lsp/project: unloadable spread sources return diagnostics" {
    const io = test_io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.sx", .data = "bad :: enum { a, b }" });
    const cases = [_]struct { source: [:0]const u8, diagnostic: []const u8 }{
        .{ .source = "..@import \"bad.sx\";", .diagnostic = "parse error" },
        .{ .source = "n :: @import \"bad.sx\"; ..n;", .diagnostic = "parse error" },
        .{ .source = "geo :: scope { ..@import \"bad.sx\"; }", .diagnostic = "parse error" },
        .{ .source = "..@import \"nope.sx\";", .diagnostic = "cannot read import" },
        .{ .source = "@import \"bad.sx\"; ..@import c { @include \"nope.h\"; };", .diagnostic = "parse error" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var dirbuf: [4096]u8 = undefined;
        const directory = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
        const path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{directory});
        var store = doc_mod.DocumentStore.init(alloc, io, &.{}, alloc);
        _ = try store.openOrUpdate(path, case.source, 1);
        var server = Server{
            .allocator = alloc,
            .documents = store,
            .transport = undefined,
            .io = io,
            .project_diag_uris = std.StringHashMap(void).init(alloc),
        };
        var found = false;
        for (server.collectProjectDiagnostics(path)) |diag| {
            found = found or std.mem.indexOf(u8, diag.message, case.diagnostic) != null;
        }
        try std.testing.expect(found);
    }
}

test "lsp/project: whole-program check attributes a reachable error to its module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = test_io();

    const dir = try std.fmt.allocPrint(alloc, ".sx-tmp/lsp-proj-test-{d}", .{std.c.getpid()});
    std.Io.Dir.createDirPath(.cwd(), io, dir) catch {};
    defer std.Io.Dir.deleteTree(.cwd(), io, dir) catch {};
    // `use` forwards a `*Move` into a by-value parameter — an error the compiler
    // only sees because `main` calls `use` (reachability). Lowering mod.sx alone
    // would miss it; the whole-program check catches it and pins it to mod.sx.
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/mod.sx", .{dir}), .data = "Move :: struct { flag: i64; }\n" ++
        "take :: (m: Move) -> i64 { return m.flag; }\n" ++
        "use :: (p: *Move) -> i64 { return take(p); }\n" });
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{dir}), .data = "@import \"mod.sx\";\n" ++
        "main :: () -> i32 { mv : Move = .{ flag = 1 }; return xx use(*mv); }\n" });

    const store = doc_mod.DocumentStore.init(alloc, io, &.{}, alloc);
    var server = Server{
        .allocator = alloc,
        .documents = store,
        .transport = undefined,
        .io = io,
        .project_diag_uris = std.StringHashMap(void).init(alloc),
    };

    var found = false;
    for (server.collectProjectDiagnostics(try std.fmt.allocPrint(alloc, "{s}/main.sx", .{dir}))) |d| {
        if (std.mem.indexOf(u8, d.message, "expected here") != null and std.mem.endsWith(u8, d.file_path, "mod.sx")) {
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "lsp/project: a project check returns its memory when it ends" {
    const io = test_io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data =
        \\main :: () -> i32 {
        \\    Cell :: struct { x: i64; }
        \\    c := Cell{ x = 1 };
        \\    return xx c.y;
        \\}
        \\
    });
    var dirbuf: [4096]u8 = undefined;
    const root = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    var session = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer session.deinit();
    var message = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer message.deinit();
    const published = try tmp.dir.createFile(io, "published", .{ .read = true });
    defer published.close(io);
    var transport = Transport.init(message.allocator(), io, undefined, published);
    var server = Server{
        .allocator = message.allocator(),
        .documents = doc_mod.DocumentStore.init(session.allocator(), io, &.{}, std.testing.allocator),
        .transport = &transport,
        .io = io,
        .root_path = root,
        .project_diag_uris = std.StringHashMap(void).init(session.allocator()),
    };
    defer {
        var docs = server.documents.by_path.valueIterator();
        while (docs.next()) |doc| doc.*.text.release();
        if (server.project_diag_arena) |arena| arena.release();
    }

    // Publishing one diagnostic fits well under this; compiling `main.sx` does not.
    const message_bound = 16 * 1024;
    var first: []const u8 = "";
    var seen: usize = 0;
    for (0..3) |_| {
        server.runProjectCheck();
        try std.testing.expect(message.queryCapacity() < message_bound);
        _ = message.reset(.retain_capacity);
        const transcript = try tmp.dir.readFileAlloc(io, "published", session.allocator(), .unlimited);
        const run = transcript[seen..];
        seen = transcript.len;
        if (first.len == 0) first = run else try std.testing.expectEqualStrings(first, run);
    }
    try std.testing.expect(std.mem.indexOf(u8, first, "/main.sx\",\"diagnostics\":[{") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "field 'y' not found on type 'Cell'") != null);
}

// ---- Context extension LSP (design/context-extension.md, context-lsp unit) ----

// Definition targets for Context fields resolve program-wide: the
// `@context.extend` declaration is found across documents, and the reading
// document needs NO import of the declaring module — the LSP twin of the
// program-global rule.
test "lsp/context: cross-file field def resolves without an import" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);

    const decl_src: [:0]const u8 = "@context.extend trace_depth: i64 = 3;";
    const decl_doc = try store.openOrUpdate("ctx_decl.sx", decl_src, 1);
    try store.analyzeDocument(decl_doc);

    // Reader: no @import of ctx_decl.sx.
    const reader_src: [:0]const u8 = "reader :: () -> i64 { return context.trace_depth; }";
    const reader_doc = try store.openOrUpdate("reader.sx", reader_src, 1);
    try store.analyzeDocument(reader_doc);

    // The declaration is discoverable from the store...
    const hit = Server.findContextExtendDecl(&store, "trace_depth") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ctx_decl.sx", hit.doc.path);
    const decl_name_off: u32 = @intCast(std.mem.indexOf(u8, decl_src, "trace_depth").?);
    try std.testing.expectEqual(decl_name_off, hit.ce.name_span.start);

    // ...and so is the member DEF the read resolves to.
    const def = Server.findMemberDefAcrossDocs(&store, "Context", "trace_depth", null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ctx_decl.sx", def.doc.path);

    // The read itself is a member USE under the cursor.
    const read_off: u32 = @intCast(std.mem.indexOf(u8, reader_src, "trace_depth").?);
    const use = Server.memberUseAt(&reader_doc.sema.?, read_off) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Context", use.owner);
}

// Find-all-references from the `@context.extend` declaration lists every
// `context.field` read and push-literal patch site program-wide.
test "lsp/context: references span reads and push sites across documents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);

    const decl_src: [:0]const u8 = "@context.extend trace_depth: i64 = 3;";
    const decl_doc = try store.openOrUpdate("ctx_decl.sx", decl_src, 1);
    try store.analyzeDocument(decl_doc);

    const reader_src: [:0]const u8 = "reader :: () -> i64 { return context.trace_depth; }";
    const reader_doc = try store.openOrUpdate("reader.sx", reader_src, 1);
    try store.analyzeDocument(reader_doc);

    const pusher_src: [:0]const u8 = "pusher :: () { push .{ trace_depth = 7 } { } }";
    const pusher_doc = try store.openOrUpdate("pusher.sx", pusher_src, 1);
    try store.analyzeDocument(pusher_doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };

    const decl_off: u32 = @intCast(std.mem.indexOf(u8, decl_src, "trace_depth").?);
    const payload = try server.referencesPayload(decl_doc, &decl_doc.sema.?, decl_off, true);

    // Declaration + read + push site.
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, payload, "\"uri\""));
    try std.testing.expect(std.mem.indexOf(u8, payload, "ctx_decl.sx") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "reader.sx") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "pusher.sx") != null);
}

// Hover on a Context field shows the declaration spelling and declaring file.
test "lsp/context: hover carries type, default, and declaring module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const decl_src: [:0]const u8 = "@context.extend ui_scale: f64 = 1.5;";
    const decl_doc = try store.openOrUpdate("ui_mod.sx", decl_src, 1);
    try store.analyzeDocument(decl_doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };

    const hover = (try server.formatContextFieldHover(decl_doc, "ui_scale")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, hover, "@context.extend ui_scale: f64 = 1.5;") != null);
    try std.testing.expect(std.mem.indexOf(u8, hover, "ui_mod.sx") != null);
}

// Completion after `context.` includes every `@context.extend` field with its
// declared type and declaring file.
test "lsp/context: completion lists extension fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const decl_src: [:0]const u8 = "@context.extend ui_scale: f64 = 1.5;\n@context.extend frame_no: i64 = 0;";
    const decl_doc = try store.openOrUpdate("ui_mod.sx", decl_src, 1);
    try store.analyzeDocument(decl_doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };

    var items = std.ArrayList(lsp.CompletionItem).empty;
    try server.appendContextFieldCompletions(&items, decl_doc.sema.?, decl_doc);

    var saw_scale = false;
    var saw_frame = false;
    for (items.items) |it| {
        if (std.mem.eql(u8, it.label, "ui_scale")) {
            saw_scale = true;
            try std.testing.expect(std.mem.indexOf(u8, it.detail.?, "f64") != null);
            try std.testing.expect(std.mem.indexOf(u8, it.detail.?, "ui_mod.sx") != null);
        }
        if (std.mem.eql(u8, it.label, "frame_no")) saw_frame = true;
    }
    try std.testing.expect(saw_scale and saw_frame);
}

// The push-literal position detector: field-name positions inside
// `push .{ … }` qualify; other braces and closed literals do not.
test "lsp/context: insidePushLiteral detection" {
    const src1 = "main :: () { push .{ tr";
    try std.testing.expect(Server.insidePushLiteral(src1, @intCast(src1.len)));

    const src2 = "main :: () { foo(.{ tr";
    try std.testing.expect(!Server.insidePushLiteral(src2, @intCast(src2.len)));

    const src3 = "main :: () { push .{ a = 1 } ";
    try std.testing.expect(!Server.insidePushLiteral(src3, @intCast(src3.len)));

    const src4 = "main :: () { pushx .{ tr";
    try std.testing.expect(!Server.insidePushLiteral(src4, @intCast(src4.len)));
}

// Hover on the bare `context` identifier enumerates the whole assembled
// Context — builtin prefix + extensions, each with its declaring module.
test "lsp/context: bare context hover enumerates the assembled struct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 =
        \\Context :: struct { allocator: i64; }
        \\@context.extend ui_scale: f64 = 1.5;
    ;
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };

    const hover = (try server.formatContextHover(doc.sema.?, doc)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, hover, "allocator") != null);
    try std.testing.expect(std.mem.indexOf(u8, hover, "ui_scale: f64") != null);
    try std.testing.expect(std.mem.indexOf(u8, hover, "main.sx") != null);
}

// Import resolution keys documents CWD-RELATIVE (the compiler's
// diagnostic-spelling contract), and the editor reads a relative `file://` URI
// as authority + absolute path — a bare `file://modules/ffi/objc_block.sx`
// lands on a nonexistent `/modules/…`. Every outgoing URI routes through
// `fileUri`, which absolutizes relative paths against the server CWD.
test "lsp/uri: relative document paths absolutize against the server cwd" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var server = Server{ .allocator = alloc, .documents = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc), .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };

    const rel = try server.fileUri("modules/ffi/objc_block.sx");
    try std.testing.expect(std.mem.startsWith(u8, rel, "file:///"));
    try std.testing.expect(std.mem.endsWith(u8, rel, "/modules/ffi/objc_block.sx"));

    const abs = try server.fileUri("/tmp/x.sx");
    try std.testing.expectEqualStrings("file:///tmp/x.sx", abs);
}

// A references payload over relative-keyed documents carries only absolute
// file:// URIs.
test "lsp/uri: references payload URIs are absolute for relative-keyed docs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 = "Move :: struct { flag: i64; } use :: (m: *Move) -> i64 { m.flag; }";
    const doc = try store.openOrUpdate("rel_dir/main.sx", src, 1);
    try store.analyzeDocument(doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };
    const flag_off: u32 = @intCast(std.mem.indexOf(u8, src, "flag").?);
    const payload = try server.referencesPayload(doc, &doc.sema.?, flag_off, true);

    try std.testing.expect(std.mem.indexOf(u8, payload, "\"uri\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "file:///") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "file://rel_dir") == null);
}

const CountingAllocator = @import("document.test.zig").CountingAllocator;

/// A semantic token decoded back to absolute 0-based line/col.
const SemTok = struct { line: u32, col: u32, len: u32, ty: u32 };

fn decodeSemTokens(alloc: std.mem.Allocator, data: []const u32) ![]const SemTok {
    var out: std.ArrayList(SemTok) = .empty;
    var line: u32 = 0;
    var col: u32 = 0;
    var i: usize = 0;
    while (i + 5 <= data.len) : (i += 5) {
        line += data[i];
        col = if (data[i] == 0) col + data[i + 1] else data[i + 1];
        try out.append(alloc, .{ .line = line, .col = col, .len = data[i + 2], .ty = data[i + 3] });
    }
    return out.items;
}

/// Drive `src` through didOpen → analyze → `textDocument/semanticTokens/full`
/// and hand back the decoded stream.
fn semTokens(alloc: std.mem.Allocator, src: [:0]const u8) ![]const SemTok {
    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);
    const sema = doc.sema orelse return error.TestUnexpectedResult;

    var server = Server{
        .allocator = alloc,
        .documents = store,
        .transport = undefined,
        .io = test_io(),
        .project_diag_uris = std.StringHashMap(void).init(alloc),
    };
    return decodeSemTokens(alloc, try server.semanticTokenData(doc, sema));
}

/// The token starting at byte `off` of `src`, or null when none does.
fn semTokenAt(toks: []const SemTok, src: [:0]const u8, off: u32) ?SemTok {
    const loc = sx.errors.SourceLoc.compute(src, off);
    for (toks) |t| {
        if (t.line == loc.line - 1 and t.col == loc.col - 1) return t;
    }
    return null;
}

fn countOfType(toks: []const SemTok, ty: u32) usize {
    var n: usize = 0;
    for (toks) |t| {
        if (t.ty == ty) n += 1;
    }
    return n;
}

test "semantic tokens: a plain string literal is one run spanning its quotes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src: [:0]const u8 = "greet :: () -> i32 { s := \"hi\"; 0 }";
    const toks = try semTokens(alloc, src);

    const quote: u32 = @intCast(std.mem.indexOfScalar(u8, src, '"').?);
    const run = semTokenAt(toks, src, quote) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(lsp.SemanticTokenType.string_, run.ty);
    try std.testing.expectEqual(@as(u32, 4), run.len);
    try std.testing.expectEqual(@as(usize, 1), countOfType(toks, lsp.SemanticTokenType.string_));
}

test "semantic tokens: interpolation splits the run and leaves the hole unclassified" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src: [:0]const u8 = "f :: (n: i32) -> i32 { s := \"a{n}b\"; n }";
    const toks = try semTokens(alloc, src);

    const quote: u32 = @intCast(std.mem.indexOfScalar(u8, src, '"').?);
    const head = semTokenAt(toks, src, quote) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(lsp.SemanticTokenType.string_, head.ty);
    try std.testing.expectEqual(@as(u32, 2), head.len);

    const tail_off: u32 = @intCast(std.mem.indexOf(u8, src, "b\"").?);
    const tail = semTokenAt(toks, src, tail_off) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(lsp.SemanticTokenType.string_, tail.ty);
    try std.testing.expectEqual(@as(u32, 2), tail.len);

    try std.testing.expectEqual(@as(usize, 2), countOfType(toks, lsp.SemanticTokenType.string_));

    // The literal is one token, so the interpolated name carries no token of its own.
    const hole: u32 = @intCast(std.mem.indexOf(u8, src, "{n}").? + 1);
    try std.testing.expect(semTokenAt(toks, src, hole) == null);
}

test "semantic tokens: a heredoc emits its content lines and not its delimiters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src: [:0]const u8 =
        \\f :: () -> i32 {
        \\    s := @string END
        \\alpha
        \\beta
        \\END;
        \\    0
        \\}
    ;
    const toks = try semTokens(alloc, src);

    const alpha: u32 = @intCast(std.mem.indexOf(u8, src, "alpha").?);
    const beta: u32 = @intCast(std.mem.indexOf(u8, src, "beta").?);
    const a_run = semTokenAt(toks, src, alpha) orelse return error.TestUnexpectedResult;
    const b_run = semTokenAt(toks, src, beta) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(lsp.SemanticTokenType.string_, a_run.ty);
    try std.testing.expectEqual(lsp.SemanticTokenType.string_, b_run.ty);
    // Each content line's run carries its terminating newline.
    try std.testing.expectEqual(@as(u32, 6), a_run.len);
    try std.testing.expectEqual(@as(u32, 5), b_run.len);
    try std.testing.expectEqual(@as(usize, 2), countOfType(toks, lsp.SemanticTokenType.string_));

    const directive: u32 = @intCast(std.mem.indexOf(u8, src, "@string").?);
    try std.testing.expect(semTokenAt(toks, src, directive) == null);
    const closer: u32 = @intCast(std.mem.indexOf(u8, src, "\nEND").? + 1);
    try std.testing.expect(semTokenAt(toks, src, closer) == null);
}

test "semantic tokens: a raw identifier's range excludes its backtick" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src: [:0]const u8 = "f :: () -> i32 { `x := 7; `x }";
    const toks = try semTokens(alloc, src);

    const tick: u32 = @intCast(std.mem.indexOfScalar(u8, src, '`').?);
    try std.testing.expect(semTokenAt(toks, src, tick) == null);
    const name = semTokenAt(toks, src, tick + 1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(lsp.SemanticTokenType.variable, name.ty);
    try std.testing.expectEqual(@as(u32, 1), name.len);
}

test "semantic tokens: a directive is a keyword and its path a string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src: [:0]const u8 = "@import \"nowhere.sx\";\nf :: () -> i32 { 0 }";
    const toks = try semTokens(alloc, src);

    const directive = semTokenAt(toks, src, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(lsp.SemanticTokenType.keyword, directive.ty);
    try std.testing.expectEqual(@as(u32, 7), directive.len);

    const quote: u32 = @intCast(std.mem.indexOfScalar(u8, src, '"').?);
    const path = semTokenAt(toks, src, quote) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(lsp.SemanticTokenType.string_, path.ty);
}

test "semantic tokens: a type keyword classifies as a type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src: [:0]const u8 = "f :: (a: i32) -> i32 { a }";
    const toks = try semTokens(alloc, src);

    const ty_off: u32 = @intCast(std.mem.indexOf(u8, src, "i32").?);
    const ty = semTokenAt(toks, src, ty_off) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(lsp.SemanticTokenType.type_, ty.ty);
    try std.testing.expectEqual(@as(u32, 3), ty.len);
}

test "semantic tokens: sema classifies functions, parameters, structs and locals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src: [:0]const u8 =
        \\Point :: struct { v: i32; }
        \\scale :: (p: *Point, k: i32) -> i32 { total := k; total }
    ;
    const toks = try semTokens(alloc, src);

    const ST = lsp.SemanticTokenType;
    const at = struct {
        fn f(t: []const SemTok, s: [:0]const u8, needle: []const u8) !SemTok {
            const off: u32 = @intCast(std.mem.indexOf(u8, s, needle) orelse return error.TestUnexpectedResult);
            return semTokenAt(t, s, off) orelse error.TestUnexpectedResult;
        }
    }.f;

    try std.testing.expectEqual(ST.struct_, (try at(toks, src, "Point ::")).ty);
    try std.testing.expectEqual(ST.function, (try at(toks, src, "scale ::")).ty);
    try std.testing.expectEqual(ST.parameter, (try at(toks, src, "p: *Point")).ty);
    try std.testing.expectEqual(ST.struct_, (try at(toks, src, "Point,")).ty);
    try std.testing.expectEqual(ST.parameter, (try at(toks, src, "k: i32")).ty);
    try std.testing.expectEqual(ST.variable, (try at(toks, src, "total :=")).ty);
}

test "semantic tokens: invalid and eof tokens classify to nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 = "f :: () -> i32 { 0 }";
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);
    const sema = doc.sema orelse return error.TestUnexpectedResult;

    try std.testing.expect(Server.classifyToken(.{ .tag = .invalid, .loc = .{ .start = 0, .end = 1 } }, sema, src) == null);
    try std.testing.expect(Server.classifyToken(.{ .tag = .eof, .loc = .{ .start = @intCast(src.len), .end = @intCast(src.len) } }, sema, src) == null);
}

test "semantic tokens: a document of only trivia emits an empty stream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const toks = try semTokens(alloc, "// nothing here\n\n");
    try std.testing.expectEqual(@as(usize, 0), toks.len);
}

test "semantic tokens: repeat requests on an unchanged document lex nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var counter = CountingAllocator{ .child = alloc };
    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, counter.allocator());
    const src: [:0]const u8 = "add :: (a: i32, b: i32) -> i32 { a + b }";
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);
    const sema = doc.sema orelse return error.TestUnexpectedResult;

    var server = Server{
        .allocator = alloc,
        .documents = store,
        .transport = undefined,
        .io = test_io(),
        .project_diag_uris = std.StringHashMap(void).init(alloc),
    };

    const lexed = counter.allocated;
    try std.testing.expect(lexed > 0);

    var n: usize = 0;
    while (n < 100) : (n += 1) {
        const data = try server.semanticTokenData(doc, sema);
        try std.testing.expect(data.len > 0);
    }

    try std.testing.expectEqual(lexed, counter.allocated);
}

fn symbolNamed(doc: *const Document, name: []const u8) ?sx.sema.Symbol {
    for (doc.sema.?.symbols) |sym| {
        if (std.mem.eql(u8, sym.name, name)) return sym;
    }
    return null;
}

test "lsp/hover: a decl carries the comment run above its line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 =
        \\// Adds two numbers.
        \\// The second line of the run.
        \\add :: (a: i32, b: i32) -> i32 { a + b }
    ;
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    const sym = symbolNamed(doc, "add") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "// Adds two numbers.\n// The second line of the run.\n\n```sx\nadd :: (a: i32, b: i32) -> i32\n```",
        try Server.formatSymbolHover(alloc, sym, doc),
    );
}

test "lsp/hover: a private decl's doc survives the modifier before its name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 = "// The window's logical scale.\nprivate ui_scale : f32 : 1.0;";
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    const sym = symbolNamed(doc, "ui_scale") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "// The window's logical scale.\n\n```sx\nui_scale :: f32\n```",
        try Server.formatSymbolHover(alloc, sym, doc),
    );
}

test "lsp/hover: a divider above a decl stays in its block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 = "// \xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\n// A point.\nPoint :: struct { x: f32; }";
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    const sym = symbolNamed(doc, "Point") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "// \xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\n// A point.\n\n```sx\nPoint :: struct { x: f32 }\n```",
        try Server.formatSymbolHover(alloc, sym, doc),
    );
}

test "lsp/hover: a blank line under the run cuts it, one above it does not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 = "x :: 1;\n\n// doc\ny :: 2;\n\n// orphan\n\nz :: 3;";
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    try std.testing.expectEqualStrings(
        "// doc\n\n```sx\ny :: \n```",
        try Server.formatSymbolHover(alloc, symbolNamed(doc, "y").?, doc),
    );
    try std.testing.expectEqualStrings(
        "```sx\nz :: \n```",
        try Server.formatSymbolHover(alloc, symbolNamed(doc, "z").?, doc),
    );
}

test "lsp/hover: a grouped field's every name shares the block above the group" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 =
        \\Point :: struct {
        \\    // Both coordinates.
        \\    x, y: f32;
        \\}
        \\use :: (p: Point) -> f32 { return p.y; }
    ;
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };
    const hover = (try server.formatStructFieldHover(doc, "Point", "y")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "    // Both coordinates.\n\n```sx\nPoint.y : f32\n```",
        hover,
    );
}

test "lsp/hover: an enum variant carries its own doc block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 =
        \\Color :: enum {
        \\    red;
        \\    // The warm one.
        \\    green;
        \\}
    ;
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };
    try std.testing.expectEqualStrings(
        "    // The warm one.\n\n```sx\nColor.green\n```",
        (try server.formatEnumVariantHover(doc, "green")) orelse return error.TestUnexpectedResult,
    );
    try std.testing.expectEqualStrings(
        "```sx\nColor.red\n```",
        (try server.formatEnumVariantHover(doc, "red")) orelse return error.TestUnexpectedResult,
    );
}

test "lsp/hover: a Context field carries its doc block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 = "// How far to trace.\n@context.extend trace_depth: i64 = 3;";
    const doc = try store.openOrUpdate("ctx.sx", src, 1);
    try store.analyzeDocument(doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };
    try std.testing.expectEqualStrings(
        "// How far to trace.\n\n```sx\n@context.extend trace_depth: i64 = 3;\n```\n\ndeclared by `ctx.sx`",
        (try server.formatContextFieldHover(doc, "trace_depth")) orelse return error.TestUnexpectedResult,
    );
}

// An imported type's members read their doc from the DEFINING document, not
// the hovering one.
test "lsp/hover: an imported struct field and enum variant keep their docs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = test_io();

    const dir = try std.fmt.allocPrint(alloc, ".sx-tmp/lsp-doc-import-{d}", .{std.c.getpid()});
    std.Io.Dir.createDirPath(.cwd(), io, dir) catch {};
    defer std.Io.Dir.deleteTree(.cwd(), io, dir) catch {};
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/mod.sx", .{dir}), .data = "Point :: struct {\n" ++
        "    // The abscissa.\n" ++
        "    x: f32;\n" ++
        "}\n" ++
        "Color :: enum {\n" ++
        "    // The warm one.\n" ++
        "    green;\n" ++
        "}\n" });
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{dir}), .data = "@import \"mod.sx\";\n" ++
        "use :: (p: Point) -> f32 { return p.x; }\n" });

    var store = doc_mod.DocumentStore.init(alloc, io, &.{}, alloc);
    const main_doc = try store.getOrLoad(try std.fmt.allocPrint(alloc, "{s}/main.sx", .{dir}));
    try store.analyzeDocument(main_doc);

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = io, .project_diag_uris = std.StringHashMap(void).init(alloc) };
    try std.testing.expectEqualStrings(
        "    // The abscissa.\n\n```sx\nPoint.x : f32\n```",
        (try server.formatStructFieldHover(main_doc, "Point", "x")) orelse return error.TestUnexpectedResult,
    );
    try std.testing.expectEqualStrings(
        "    // The warm one.\n\n```sx\nColor.green\n```",
        (try server.formatEnumVariantHover(main_doc, "green")) orelse return error.TestUnexpectedResult,
    );
}

// A defining document with no AST renders the symbol fallback without
// a comment; no other document's root can supply a decl node or a comment.
test "lsp/hover: a null-root defining document falls back to the symbol alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const main_src: [:0]const u8 = "// The hovering file's own note.\nhelper :: () -> i64 { return 1; }";
    const main_doc = try store.openOrUpdate("main.sx", main_src, 1);
    try store.analyzeDocument(main_doc);

    const other_src: [:0]const u8 = "// The defining file's note.\nhelper :: 7;";
    const other_doc = try store.openOrUpdate("other.sx", other_src, 1);
    try std.testing.expectEqual(null, other_doc.root);

    var sym = symbolNamed(main_doc, "helper") orelse return error.TestUnexpectedResult;
    sym.origin = "other.sx";
    sym.def_span = .{ .start = 29, .end = 35 };
    sym.kind = .constant;
    sym.ty = null;

    var server = Server{ .allocator = alloc, .documents = store, .transport = undefined, .io = test_io(), .project_diag_uris = std.StringHashMap(void).init(alloc) };
    try std.testing.expectEqual(@as(*const Document, other_doc), server.resolveSymbolDoc(main_doc, sym));
    try std.testing.expectEqualStrings(
        "```sx\nhelper :: (constant)\n```",
        try Server.formatSymbolHover(alloc, sym, other_doc),
    );
}

test "lsp/hover: a site with no source start yields no doc" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const src: [:0]const u8 = "// A note.\nx :: 1;";
    const doc = try store.openOrUpdate("main.sx", src, 1);
    try store.analyzeDocument(doc);

    try std.testing.expectEqual(null, doc.docFor(sx.ast.no_source_start, "x"));
    // A site that spells another name belongs to another source.
    try std.testing.expectEqual(null, doc.docFor(11, "y"));
    try std.testing.expectEqualStrings("// A note.", doc.docFor(11, "x").?);
}

test "editor namespace signatures types and navigation select the same declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const left = try store.openOrUpdate("left.sx", "Item :: struct { value: i64; } read :: () -> i64 { 1 }", 1);
    const right = try store.openOrUpdate("right.sx", "Item :: struct { value: bool; } read :: () -> bool { true }", 1);
    try store.analyzeDocument(left);
    try store.analyzeDocument(right);
    const doc = try store.openOrUpdate("main.sx",
        \\a :: @import "left.sx";
        \\b :: @import "right.sx";
        \\main :: () { x := a.read(); y := b.read(); }
    , 1);
    try store.analyzeDocument(doc);
    const sema = doc.sema.?;
    const a = sema.selection.select("a.read").?;
    const b = sema.selection.select("b.read").?;
    try std.testing.expect(!std.meta.eql(a, b));
    try std.testing.expect(std.meta.eql(a, left.sema.?.selection.select("read").?));
    try std.testing.expect(std.meta.eql(b, right.sema.?.selection.select("read").?));
    try std.testing.expectEqual(@as(u8, 64), sema.fn_signatures.get("a.read").?.return_type.signed);
    try std.testing.expect(sema.fn_signatures.get("b.read").?.return_type == .boolean);
    try std.testing.expectEqual(@as(u8, 64), sema.struct_types.get("a.Item").?.field_types[0].signed);
    try std.testing.expect(sema.struct_types.get("b.Item").?.field_types[0] == .boolean);
    try std.testing.expect(!sema.fn_signatures.local.contains("a.read"));
    try std.testing.expect(!sema.struct_types.local.contains("b.Item"));
    var server: Server = undefined;
    server.documents = store;
    const lookup = server.findSelectedDecl(sema, doc, "b.Item").?;
    try std.testing.expect(lookup.doc == right);
    try std.testing.expect(lookup.node == sema.selection.select("b.Item").?.info().node.?);
}

test "generic member navigation and completion use the instance author" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const left = try store.openOrUpdate("left.sx", "Box :: struct ($T: Type) { value: i64; }", 1);
    const right = try store.openOrUpdate("right.sx", "Box :: struct ($T: Type) { value: bool; }", 1);
    try store.analyzeDocument(left);
    try store.analyzeDocument(right);
    const doc = try store.openOrUpdate("main.sx",
        \\a :: @import "left.sx";
        \\b :: @import "right.sx";
        \\Alias :: b.Box;
        \\main :: () { x := a.Box(i64){}; v := Alias(i64){}; y := *v; x.value; y.value; }
    , 1);
    try store.analyzeDocument(doc);
    const sema = doc.sema.?;
    const offset: u32 = @intCast(std.mem.indexOf(u8, doc.source, "y.value").? + 2);
    const member = Server.memberUseAt(&sema, offset).?;
    try std.testing.expectEqual(right.sema.?.selection.select("Box").?, member.declaration.?);
    const definition = Server.findMemberDefAcrossDocs(&store, member.owner, member.name, member.declaration).?;
    try std.testing.expectEqual(@as(*const Document, right), definition.doc);
    var server: Server = undefined;
    server.allocator = alloc;
    server.documents = store;
    var completions = std.ArrayList(lsp.CompletionItem).empty;
    try server.collectMemberCompletions(&completions, sema, doc, "y");
    try std.testing.expectEqual(@as(usize, 1), completions.items.len);
    try std.testing.expectEqualStrings("bool", completions.items[0].detail.?);
    try std.testing.expectEqualStrings("```sx\nAlias(i64).value : bool\n```", (try server.formatInstanceFieldHover(member.instance.?, "value")).?);
}

fn scopeRequest(alloc: std.mem.Allocator, method: []const u8, needle: []const u8) !std.json.Value {
    const io = test_io();
    var store = doc_mod.DocumentStore.init(alloc, io, &.{}, alloc);
    const lib = try store.openOrUpdate("lib.sx",
        \\Item :: struct { plain: i32; }
        \\read :: () -> i32 { 1 }
        \\geo :: scope { Item :: struct { scoped: i64; } read :: () -> i64 { 2 } }
    , 1);
    try store.analyzeDocument(lib);
    const doc = try store.openOrUpdate("main.sx",
        \\@import "lib.sx";
        \\n :: @import "lib.sx";
        \\main :: () { a: n.Item = ---; b: geo.Item = ---; x := n.read(); y := geo.read(); }
    , 1);
    try store.analyzeDocument(doc);
    const offset: u32 = @intCast(std.mem.indexOf(u8, doc.source, needle).? + std.mem.indexOfScalar(u8, needle, '.').? + 1);
    return requestAt(alloc, store, doc, method, offset);
}

fn requestAt(alloc: std.mem.Allocator, store: doc_mod.DocumentStore, doc: *const Document, method: []const u8, offset: u32) !std.json.Value {
    const io = test_io();
    const pos = Server.spanToRange(doc.source, .{ .start = offset, .end = offset }).start;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(io, "response", .{});
    defer out.close(io);
    var input = std.Io.Reader.fixed("");
    var transport = Transport.init(alloc, io, &input, out);
    var server = Server{ .allocator = alloc, .documents = store, .transport = &transport, .io = io, .project_diag_uris = std.StringHashMap(void).init(alloc) };
    const request = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","id":1,"method":"textDocument/{s}","params":{{"textDocument":{{"uri":"file://{s}"}},"position":{{"line":{d},"character":{d}}}}}}}
    , .{ method, doc.path, pos.line, pos.character });
    try std.testing.expect(server.handleMessage(request));
    const wire = try tmp.dir.readFileAlloc(io, "response", alloc, .limited(1024 * 1024));
    var reader = std.Io.Reader.fixed(wire);
    var response_transport = Transport.init(alloc, io, &reader, out);
    const response = try std.json.parseFromSlice(std.json.Value, alloc, try response_transport.readMessage(), .{});
    return response.value.object.get("result").?;
}

test "lsp/hover: imported scope members render their selected declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const result = try scopeRequest(alloc, "hover", "geo.Item");
    try std.testing.expect(result == .object);
    try std.testing.expectEqualStrings("```sx\nItem :: struct { scoped: i64 }\n```", result.object.get("contents").?.object.get("value").?.string);
    const function = try scopeRequest(alloc, "hover", "geo.read");
    try std.testing.expect(function == .object);
    try std.testing.expectEqualStrings("```sx\nread :: () -> i64\n```", function.object.get("contents").?.object.get("value").?.string);
}

test "lsp/hover: a function's parameter and return types read as declared" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const lib = try store.openOrUpdate("lib.sx",
        \\encode :: (bytes: []u8, at: *i64) -> string { "" }
        \\read :: (path: string) -> ?string { null }
        \\load :: (n: ?[]u8) -> (i64, !) { 0 }
    , 1);
    try store.analyzeDocument(lib);
    const doc = try store.openOrUpdate("main.sx",
        \\n :: @import "lib.sx";
        \\main :: () { s := n.encode("", null); f := n.read("x"); g := n.load(null); }
    , 1);
    try store.analyzeDocument(doc);
    const cases = [_]struct { needle: []const u8, hover: []const u8 }{
        .{ .needle = "n.encode", .hover = "```sx\nencode :: (bytes: []u8, at: *i64) -> string\n```" },
        .{ .needle = "n.read", .hover = "```sx\nread :: (path: string) -> ?string\n```" },
        .{ .needle = "n.load", .hover = "```sx\nload :: (n: ?[]u8) -> (i64, !)\n```" },
    };
    for (cases) |c| {
        const result = try requestAt(alloc, store, doc, "hover", @intCast(std.mem.indexOf(u8, doc.source, c.needle).? + 2));
        try std.testing.expectEqualStrings(c.hover, result.object.get("contents").?.object.get("value").?.string);
    }
}

test "lsp/hover: an array length and an inline struct read as declared" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const lib = try store.openOrUpdate("lib.sx",
        \\shift :: (b: [1 << 3]u8) { }
        \\neg :: (b: [-1]u8) { }
        \\par :: (b: [(2 + 1) * 2]u8) { }
        \\meth :: (x: struct { a: i64; get :: (s: *@This()) -> i64 { s.a } }) { }
    , 1);
    try store.analyzeDocument(lib);
    const doc = try store.openOrUpdate("main.sx",
        \\n :: @import "lib.sx";
        \\main :: () { n.shift(); n.neg(); n.par(); n.meth(); }
    , 1);
    try store.analyzeDocument(doc);
    const cases = [_]struct { needle: []const u8, hover: []const u8 }{
        .{ .needle = "n.shift", .hover = "```sx\nshift :: (b: [1 << 3]u8)\n```" },
        .{ .needle = "n.neg", .hover = "```sx\nneg :: (b: [-1]u8)\n```" },
        .{ .needle = "n.par", .hover = "```sx\npar :: (b: [(2 + 1) * 2]u8)\n```" },
        .{ .needle = "n.meth", .hover = "```sx\nmeth :: (x: struct { a: i64; get :: (s: *@This()) -> i64 { s.a; } })\n```" },
    };
    for (cases) |c| {
        const result = try requestAt(alloc, store, doc, "hover", @intCast(std.mem.indexOf(u8, doc.source, c.needle).? + 2));
        try std.testing.expectEqualStrings(c.hover, result.object.get("contents").?.object.get("value").?.string);
    }
}

test "lsp/hover: a C-imported function shows its parameter and return types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = doc_mod.DocumentStore.init(alloc, test_io(), &.{}, alloc);
    const doc = try store.openOrUpdate("examples/cimport/main.sx",
        \\cu :: @import c { @include "2696-cimport-const-char-pointer/text.h"; };
        \\main :: () { n := cu.text_length("x"); t := cu.text_tag(); }
    , 1);
    try store.analyzeDocument(doc);
    const cases = [_]struct { needle: []const u8, hover: []const u8 }{
        .{ .needle = "cu.text_length", .hover = "```sx\ntext_length :: (s: [*:0]u8) -> i32\n```" },
        .{ .needle = "cu.text_tag", .hover = "```sx\ntext_tag :: () -> [*:0]u8\n```" },
    };
    for (cases) |c| {
        const result = try requestAt(alloc, store, doc, "hover", @intCast(std.mem.indexOf(u8, doc.source, c.needle).? + 3));
        try std.testing.expectEqualStrings(c.hover, result.object.get("contents").?.object.get("value").?.string);
    }
}

test "lsp/completion: imported scope lists its members" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try scopeRequest(arena.allocator(), "completion", "geo.Item");
    const items = result.object.get("items").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    var found_item = false;
    var found_read = false;
    for (items) |item| {
        const label = item.object.get("label").?.string;
        found_item = found_item or std.mem.eql(u8, label, "Item");
        if (std.mem.eql(u8, label, "read")) {
            found_read = true;
            try std.testing.expectEqualStrings("() -> i64", item.object.get("detail").?.string);
        }
    }
    try std.testing.expect(found_item and found_read);
}
