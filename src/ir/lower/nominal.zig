const std = @import("std");
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const mod_mod = @import("../module.zig");
const type_bridge = @import("../type_bridge.zig");
const imports = @import("../../imports.zig");
const program_index_mod = @import("../program_index.zig");
const resolver_mod = @import("../resolver.zig");
const cvariadic = @import("cvariadic.zig");
const StructTemplate = program_index_mod.StructTemplate;
const TemplateParam = program_index_mod.TemplateParam;

const TypeId = types.TypeId;
const StringId = types.StringId;
const Module = mod_mod.Module;
const FuncId = @import("../inst.zig").FuncId;

const lower = @import("../lower.zig");
const Lowering = lower.Lowering;
const VisibleStructAuthor = Lowering.VisibleStructAuthor;
const structDeclOfRaw = Lowering.structDeclOfRaw;

/// A method selected from the concrete plain-struct TypeId's nominal author.
/// `source` is retained with the declaration so signatures and bodies resolve
/// in the module that authored the layout.
pub const PlainStructMethod = struct {
    fd: *const ast.FnDecl,
    owner_ty: TypeId,
    source: ?[]const u8,
};

/// Source-aware result for a static type head (`Thing.make` / `ns.Thing.make`).
/// Ambiguity and visibility are kept distinct so lowering can preserve the
/// existing loud diagnostics while inference remains side-effect-free.
pub const StaticStructHead = union(enum) {
    resolved: TypeId,
    ambiguous,
    not_visible,
    none,
};

fn staticHeadInSource(self: *Lowering, name: []const u8, raw: bool, source: ?[]const u8) StaticStructHead {
    const from = source orelse {
        const sid = self.module.types.internString(name);
        return if (self.module.types.findByName(sid)) |ty| .{ .resolved = ty } else .none;
    };
    return switch (self.selectNominalLeaf(name, self.environmentForSource(from).?, raw)) {
        .resolved => |ty| .{ .resolved = ty },
        .ambiguous => .ambiguous,
        // A privately-authored-elsewhere head is exactly as unreachable as a
        // namespaced-only one for static-call purposes.
        .not_visible, .private_elsewhere => .not_visible,
        .pending, .forward, .undeclared, .not_a_type => .none,
    };
}

fn staticSelectedHead(self: *Lowering, member: Lowering.QualifiedMember, raw: bool) StaticStructHead {
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    self.setAuthorContext(member.author.id);
    return staticHeadInSource(self, member.member, raw, member.author.source);
}

/// Resolve the nominal TypeId named by a static-call head without emitting a
/// diagnostic. A namespace-qualified head is resolved from the namespace's
/// target module, so `a.Thing.make()` selects a's `Thing` even when another
/// namespace also declares `Thing`.
pub fn staticStructHead(self: *Lowering, node: *const Node) StaticStructHead {
    return switch (node.data) {
        .identifier => |id| switch (self.namespaceAliasVerdict(id.name)) {
            // A visible namespace alias owns `pkg.member`; do not let an
            // unrelated hidden type named `pkg` hijack that domain. The
            // namespace-call gate diagnoses an ambiguous alias itself.
            .target, .ambiguous => .none,
            .none => staticHeadInSource(self, id.name, id.is_raw, self.current_source_file),
        },
        .type_expr => |te| blk: {
            if (std.mem.indexOfScalar(u8, te.name, '.') != null) {
                switch (self.qualifiedMemberVerdict(te.name)) {
                    .selected => |sel| break :blk staticSelectedHead(self, sel, te.is_raw),
                    .ambiguous => break :blk .ambiguous,
                    .missing => break :blk .none,
                    .not_qualified => {},
                }
            }
            break :blk staticHeadInSource(self, te.name, te.is_raw, self.current_source_file);
        },
        .field_access => |fa| blk: {
            const path = self.qualifiedTypeName(node) orelse break :blk .none;
            defer self.alloc.free(path);
            break :blk switch (self.qualifiedMemberVerdict(path)) {
                .selected => |sel| staticSelectedHead(self, sel, fa.field_is_raw),
                .ambiguous => .ambiguous,
                .not_qualified, .missing => .none,
            };
        },
        else => .none,
    };
}

/// Select a method owned by the concrete nominal `ty`: first an inline method
/// from the struct declaration, then a uniquely matching nullary-protocol impl
/// method. Pointer receivers are dereferenced once, matching
/// `getStructTypeName` and the call dispatch path. Generic-struct instances use
/// their separate author stamp and therefore intentionally do not appear in
/// this map.
pub fn plainStructOwnerType(self: *Lowering, ty: TypeId) TypeId {
    var owner_ty = ty;
    if (!owner_ty.isBuiltin()) {
        const info = self.module.types.get(owner_ty);
        if (info == .pointer) owner_ty = info.pointer.pointee;
    }
    return owner_ty;
}

/// Whether `ty` is a concrete plain struct whose declaration provenance is
/// known. Once this is true, a missing method is authoritative: callers must
/// not consult the lossy global `StructName.method` compatibility map, where a
/// different module's same-display-name struct may have registered that name.
pub fn hasPlainStructAuthor(self: *Lowering, ty: TypeId) bool {
    return self.plain_struct_authors.contains(plainStructOwnerType(self, ty));
}

/// Whether a method `plainStructMethod` does not find on `ty` is absent: `ty`
/// is a plain struct whose author is known, or a builtin type, whose methods
/// are exactly its impls. A type declared with the backtick escape of a
/// builtin's name shares that name in the `Name.method` map.
pub fn methodSetIsKnown(self: *Lowering, ty: TypeId) bool {
    return plainStructOwnerType(self, ty).isBuiltin() or self.hasPlainStructAuthor(ty);
}

fn selectPlainStructMethod(self: *Lowering, ty: TypeId, method: []const u8, include_protocol_defaults: bool) ?PlainStructMethod {
    const owner_ty = plainStructOwnerType(self, ty);
    if (self.plain_struct_authors.get(owner_ty)) |author| {
        if (Lowering.structMethodFn(author.decl, method)) |fd| {
            return .{ .fd = fd, .owner_ty = owner_ty, .source = author.source };
        }
    } else if (!implsOnly(self, owner_ty)) return null;

    // `impl P for Thing` methods also live in the flat `Thing.method` name
    // map. Select them by concrete TypeId before consulting that lossy map,
    // otherwise two modules' distinct `Thing` impls cross-bind. If one concrete
    // type supplies the same method through multiple protocols, fall through to
    // the name map rather than silently choosing between genuinely distinct
    // implementations.
    const method_id = self.module.types.internString(method);
    var selected: ?PlainStructMethod = null;
    var it = self.protocol_impl_methods.iterator();
    while (it.next()) |entry| {
        if (entry.key_ptr.concrete != owner_ty or entry.key_ptr.method != method_id) continue;
        if (!include_protocol_defaults and entry.value_ptr.is_synthesized_default) continue;
        const candidate: PlainStructMethod = .{
            .fd = entry.value_ptr.fd,
            .owner_ty = owner_ty,
            .source = entry.value_ptr.source,
        };
        if (selected) |prior| {
            if (prior.fd != candidate.fd) return null;
        } else {
            selected = candidate;
        }
    }
    return selected;
}

/// An enum, a union or a builtin type declares no methods in a body: its
/// methods are the ones its `impl` blocks register.
fn implsOnly(self: *Lowering, ty: TypeId) bool {
    if (ty.isBuiltin()) return true;
    return switch (self.module.types.get(ty)) {
        .@"enum", .@"union" => true,
        else => false,
    };
}

pub fn plainStructMethod(self: *Lowering, ty: TypeId, method: []const u8) ?PlainStructMethod {
    const owner_ty = plainStructOwnerType(self, ty);
    if (self.protocol_default_dispatch) |domain| {
        if (domain.concrete == owner_ty) {
            // Inside a synthesized default, calls on `self` belong to that
            // exact protocol impl before they belong to the concrete type's
            // inherent namespace. This is deliberately scoped by
            // `lowerFunctionBodyInto`; ordinary and explicit impl bodies see
            // `protocol_default_dispatch == null` and retain inherent-first
            // lookup. `protocolDispatchMethod` is identity-keyed and its
            // adoption path excludes foreign synthesized defaults.
            const protocol_name = self.module.types.getString(domain.protocol_name);
            if (self.protocolResolver().protocolDispatchMethod(domain.protocol, protocol_name, owner_ty, method)) |impl_method| {
                return .{
                    .fd = impl_method.fd,
                    .owner_ty = owner_ty,
                    .source = impl_method.source,
                };
            }
        }
    }
    return selectPlainStructMethod(self, ty, method, true);
}

/// Method body eligible for adoption by an explicit empty/partial protocol
/// impl. A synthesized default belongs only to its declaring protocol and must
/// never satisfy another protocol's required method.
pub fn plainStructAdoptableMethod(self: *Lowering, ty: TypeId, method: []const u8) ?PlainStructMethod {
    return selectPlainStructMethod(self, ty, method, false);
}

/// Internal dispatch key for a selected plain-struct method. The first/single
/// author takes the plain `Name.method` key. A shadow author includes its
/// nominal id so independently monomorphized generic methods cannot collide;
/// this key is compiler-internal and does not alter SX spelling.
pub fn plainStructMethodName(self: *Lowering, method: PlainStructMethod) []const u8 {
    const eff = self.accessorEffName(method.fd);
    if (method.owner_ty.isBuiltin())
        return std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ self.formatTypeName(method.owner_ty), eff }) catch @panic("out of memory");
    const name_id: types.StringId, const nominal_id: u32 = switch (self.module.types.get(method.owner_ty)) {
        .@"struct" => |s| .{ s.name, s.nominal_id },
        .@"enum" => |e| .{ e.name, e.nominal_id },
        .@"union" => |u| .{ u.name, u.nominal_id },
        else => return method.fd.name,
    };
    const name = self.module.types.getString(name_id);
    if (nominal_id == 0)
        return std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ name, eff }) catch @panic("out of memory");
    // `$` is not legal inside a user identifier, so this internal segment
    // cannot collide with a real source-level struct such as `Thing__n1`.
    return std.fmt.allocPrint(self.alloc, "{s}$nominal{d}.{s}", .{ name, nominal_id, eff }) catch @panic("out of memory");
}

/// Author source for signature/body resolution. A selected nominal method with
/// no source would make caller-context fallback silently bind unrelated names;
/// treat that as an internal invariant violation instead.
pub fn plainStructMethodSource(method: PlainStructMethod) []const u8 {
    return method.source orelse method.fd.body.source_file orelse
        std.debug.panic("plain struct method '{s}' has no author source", .{method.fd.name});
}

/// Materialize the selected declaration into its identity-addressed FuncId.
/// Lowering directly into the slot registered for this AST declaration keeps
/// a same-named method from being lowered into another author's function.
pub fn ensurePlainStructMethodLowered(self: *Lowering, method: PlainStructMethod) FuncId {
    const name = self.plainStructMethodName(method);
    const fid = self.declFuncId(method.fd) orelse
        std.debug.panic("plain struct method '{s}' has no decl-identity function slot", .{method.fd.name});
    if (!self.lowered_fids.contains(fid)) {
        self.lowered_fids.put(fid, {}) catch @panic("out of memory");
        self.lowerFunctionBodyInto(method.fd, fid, name);
    }
    return fid;
}

/// Register a `Foo :: error { A, B }` declaration as an error-set type.
/// Rejects an empty set here (sema gate) since type_bridge has no
/// diagnostics; non-empty sets are interned via type_bridge.
pub fn registerErrorSetDecl(self: *Lowering, node: *const Node) void {
    const esd = node.data.error_set_decl;
    if (esd.tag_names.len == 0) {
        if (self.diagnostics) |diags| {
            diags.addFmt(.err, node.span, "error set '{s}' must declare at least one tag", .{esd.name});
        }
        return;
    }
    internErrorSetSlot(self, &node.data.error_set_decl);
    registerPayloadShapes(self, &node.data.error_set_decl);
}

/// Name each member's inline payload struct after the member, and record the
/// field defaults it declares, so `.Member{ … }` reads as that struct's own
/// literal — empty braces included.
fn registerPayloadShapes(self: *Lowering, esd: *const ast.ErrorSetDecl) void {
    if (esd.tag_types.len != esd.tag_names.len) return;
    for (esd.tag_types, esd.tag_names) |maybe_payload, tag_name| {
        const payload = maybe_payload orelse continue;
        if (payload.data != .struct_decl) continue;
        const ty = self.resolveInner(payload);
        qualifyAnonType(self, &self.module.types, ty, esd.name, tag_name);
        const declared = payload.data.struct_decl.field_defaults;
        var any = false;
        for (declared) |d| any = any or d != null;
        if (!any) continue;
        const defaults = self.alloc.alloc(?*const Node, declared.len) catch return;
        for (declared, defaults) |d, *slot| {
            slot.* = d;
            // A default lowers wherever a literal leaves its field out, so it
            // carries the declaring source to resolve its bare names over.
            if (d) |n| {
                if (n.source_file == null) n.source_file = self.current_source_file;
            }
        }
        self.struct_defaults_by_tid.put(ty, defaults) catch {};
    }
}

/// Intern `esd`'s member set and record the `decl_key → TypeId` so a
/// reference selects this author (`namedRefTid`) rather than first-author
/// name lookup.
fn internErrorSetSlot(self: *Lowering, esd: *const ast.ErrorSetDecl) void {
    const table = &self.module.types;
    const decl_key: *const anyopaque = @ptrCast(esd);
    const info = type_bridge.errorSetDeclInfo(esd, table, self);
    // The forward-reference stub a signature naming this set before it
    // registered left under the spelling BECOMES the set, so both spellings
    // address one TypeId.
    const id = if (adoptableForwardStub(table, info.@"error".name, info)) |stub| blk: {
        table.replaceKeyedInfo(stub, info);
        break :blk stub;
    } else table.intern(info);
    table.setErrorOwnerType(decl_key, id);
    table.type_decl_tids.put(decl_key, id) catch {};
}

/// Give a GENUINE same-name ERROR-SET shadow author its slot before any
/// signature resolves, so a forward reference from `f :: (e: E)` binds the
/// querying module's own author instead of whichever same-name type interned
/// first. A set reserving under a name a `meta.define` filled is refused; a
/// body-local set never reserves, so it stays a type of its own.
pub fn reserveShadowErrorSetSlot(self: *Lowering, esd: *const ast.ErrorSetDecl) void {
    if (esd.tag_names.len == 0) return; // the empty-set diagnostic is registration's
    const table = &self.module.types;
    if (!table.type_decl_tids.contains(@ptrCast(esd)))
        _ = refusesMetaDefinedName(self, .{ .error_set_decl = esd }, table.internString(esd.name));
    internErrorSetSlot(self, esd);
}

/// The `nominal_id` stamped on a nominal `TypeInfo` (0 for non-nominal /
/// structural). Reading it back lets a re-registration preserve the slot's
/// existing key when refreshing a forward-stubbed body.
pub fn nominalIdOf(info: types.TypeInfo) u32 {
    return switch (info) {
        .@"struct" => |s| s.nominal_id,
        .@"enum" => |e| e.nominal_id,
        .@"union" => |u| u.nominal_id,
        else => 0,
    };
}

/// Return `info` with its nominal arm's `nominal_id` set to `nid` (a no-op for
/// non-nominal infos). Used to build the key-matching body for
/// `updatePreservingKey` after a shadow author interned at a nonzero id.
pub fn stampNominalId(info: types.TypeInfo, nid: u32) types.TypeInfo {
    var out = info;
    switch (out) {
        .@"struct" => |*s| s.nominal_id = nid,
        .@"enum" => |*e| e.nominal_id = nid,
        .@"union" => |*u| u.nominal_id = nid,
        else => {},
    }
    return out;
}

/// Reserve a GENUINE same-name STRUCT shadow author's DISTINCT nominal slot
/// BEFORE any field resolves, so a self / forward / mutual reference to a shadow
/// name (`next: *Box`; `peer: *Node` where Node is a shadow declared later)
/// binds to ITS nominal TypeId via `type_decl_tids` instead of the global
/// findByName first-author fallback. Called only from the
/// `scanDecls` genuine-shadow pass, which has already established that ≥2
/// distinct struct decls author this name; ALL of them reserve — the FIRST at
/// id 0, the rest at fresh nonzero ids — so none falls through to the name-only
/// `findByName` (which does not uniquely identify the first author once a
/// shadow is interned). Idempotent per decl key: an already-reserved decl returns
/// before re-invoking `shadowNominalId`, so the shadow id is computed once.
/// Generic templates resolve lazily on instantiation and are skipped.
pub fn reserveShadowStructSlot(self: *Lowering, sd: *const ast.StructDecl) void {
    if (sd.type_params.len > 0) return;
    const table = &self.module.types;
    const decl_key: *const anyopaque = @ptrCast(sd);
    if (table.type_decl_tids.contains(decl_key)) return;
    const name_id = table.internString(sd.name);
    const nominal_id = self.shadowNominalId(name_id); // 0 for the first author, nonzero for the rest
    const reserved = table.internNominal(.{ .@"struct" = .{ .name = name_id, .fields = &.{} } }, nominal_id);
    table.type_decl_tids.put(decl_key, reserved) catch {};
}

/// Reserve a GENUINE same-name ENUM shadow author's DISTINCT nominal slot
/// up-front — the enum twin of `reserveShadowStructSlot`. The reserved
/// slot's KIND is `.enum`, what `buildEnumInfo` produces, because
/// `internNamedTypeDecl` later refreshes the body via `updatePreservingKey`,
/// whose key-stability assert compares the FULL info tag. The empty body is
/// not part of the intern key (name + nominal id only), so the real body
/// fills in freely.
pub fn reserveShadowEnumSlot(self: *Lowering, ed: *const ast.EnumDecl) void {
    const table = &self.module.types;
    const decl_key: *const anyopaque = @ptrCast(ed);
    if (table.type_decl_tids.contains(decl_key)) return;
    const name_id = table.internString(ed.name);
    const nominal_id = self.shadowNominalId(name_id);
    const empty: types.TypeInfo = .{ .@"enum" = .{ .name = name_id, .variants = &.{} } };
    const reserved = table.internNominal(empty, nominal_id);
    table.type_decl_tids.put(decl_key, reserved) catch {};
}

/// Reserve a GENUINE same-name UNION shadow author's DISTINCT nominal slot
/// up-front — the union twin of `reserveShadowStructSlot`.
pub fn reserveShadowUnionSlot(self: *Lowering, ud: *const ast.UnionDecl) void {
    const table = &self.module.types;
    const decl_key: *const anyopaque = @ptrCast(ud);
    if (table.type_decl_tids.contains(decl_key)) return;
    const name_id = table.internString(ud.name);
    const nominal_id = self.shadowNominalId(name_id);
    const reserved = table.internNominal(.{ .@"union" = .{ .name = name_id, .fields = &.{} } }, nominal_id);
    table.type_decl_tids.put(decl_key, reserved) catch {};
}

/// Reserve a nullary protocol shadow as the protocol-backed struct slot that
/// `registerProtocolDecl` will later fill. Parameterized protocols are
/// compile-time templates and deliberately have no runtime TypeId.
pub fn reserveShadowProtocolSlot(self: *Lowering, pd: *const ast.ProtocolDecl) void {
    if (pd.type_params.len > 0) return;
    const table = &self.module.types;
    const decl_key: *const anyopaque = @ptrCast(pd);
    if (table.type_decl_tids.contains(decl_key)) return;
    const name_id = table.internString(pd.name);
    const nominal_id = self.shadowNominalId(name_id);
    const reserved = table.internNominal(.{ .@"struct" = .{
        .name = name_id,
        .fields = &.{},
        .is_protocol = true,
    } }, nominal_id);
    table.type_decl_tids.put(decl_key, reserved) catch {};
}

pub fn reserveShadowOpenSetSlot(self: *Lowering, osd: *const ast.OpenSetDecl) void {
    const table = &self.module.types;
    const decl_key: *const anyopaque = @ptrCast(osd);
    if (table.type_decl_tids.contains(decl_key)) return;
    const name_id = table.internString(osd.name);
    const nominal_id = self.shadowNominalId(name_id);
    const reserved = table.internNominal(.{ .@"enum" = .{ .name = name_id, .variants = &.{} } }, nominal_id);
    table.type_decl_tids.put(decl_key, reserved) catch {};
}

/// A top-level NAMED type decl the genuine-shadow scan tracks, KIND-tagged so
/// same-name authors of DIFFERENT kinds (a `struct Foo` and an `enum Foo`) are
/// NOT mistaken for one shadow group. Carries the stable decl pointer (the
/// `decl_key` / raw-facts identity) so the scan de-dups by decl identity, and
/// dispatches the per-kind reservation; a new kind is added here.
const ShadowTypeDecl = union(enum) {
    @"struct": *const ast.StructDecl,
    @"enum": *const ast.EnumDecl,
    @"union": *const ast.UnionDecl,
    @"error": *const ast.ErrorSetDecl,
    protocol: *const ast.ProtocolDecl,
    open_set: *const ast.OpenSetDecl,

    pub fn key(self: ShadowTypeDecl) *const anyopaque {
        return switch (self) {
            inline else => |p| @ptrCast(p),
        };
    }
    pub fn name(self: ShadowTypeDecl) []const u8 {
        return switch (self) {
            inline else => |p| p.name,
        };
    }
    pub fn isGeneric(self: ShadowTypeDecl) bool {
        return switch (self) {
            .@"struct" => |p| p.type_params.len > 0,
            .protocol => |p| p.type_params.len > 0,
            else => false,
        };
    }
};

/// Classify a top-level node as the NAMED type decl it authors — a bare
/// `struct`/`enum`/`union` node, or a `const_decl` whose value is one — so the
/// genuine-shadow scan enumerates all three kinds uniformly. Null when the node
/// is not a struct/enum/union author. A new kind extends it by adding itself
/// here.
pub fn topLevelTypeDecl(decl: *const Node) ?ShadowTypeDecl {
    return switch (decl.data) {
        .struct_decl => .{ .@"struct" = &decl.data.struct_decl },
        .enum_decl => .{ .@"enum" = &decl.data.enum_decl },
        .union_decl => .{ .@"union" = &decl.data.union_decl },
        .error_set_decl => .{ .@"error" = &decl.data.error_set_decl },
        .protocol_decl => .{ .protocol = &decl.data.protocol_decl },
        .open_set_decl => .{ .open_set = &decl.data.open_set_decl },
        .const_decl => |cd| switch (cd.value.data) {
            .struct_decl => .{ .@"struct" = &cd.value.data.struct_decl },
            .enum_decl => .{ .@"enum" = &cd.value.data.enum_decl },
            .union_decl => .{ .@"union" = &cd.value.data.union_decl },
            .error_set_decl => .{ .@"error" = &cd.value.data.error_set_decl },
            else => null,
        },
        else => null,
    };
}

/// Dispatch a genuine-shadow reservation to the matching per-kind reserver.
pub fn reserveShadowSlot(self: *Lowering, td: ShadowTypeDecl) void {
    switch (td) {
        .@"struct" => |sd| self.reserveShadowStructSlot(sd),
        .@"enum" => |ed| self.reserveShadowEnumSlot(ed),
        .@"union" => |ud| self.reserveShadowUnionSlot(ud),
        .@"error" => |esd| self.reserveShadowErrorSetSlot(esd),
        .protocol => |pd| self.reserveShadowProtocolSlot(pd),
        .open_set => |osd| self.reserveShadowOpenSetSlot(osd),
    }
}

/// A body-local named type is a nominal type of its own, distinct from every
/// same-named type in the program, so its slot is reserved under a fresh
/// nominal id before it registers.
pub fn reserveLocalTypeSlot(self: *Lowering, decl: *const Node) void {
    const td = topLevelTypeDecl(decl) orelse return;
    const table = &self.module.types;
    if (td.isGeneric() or table.type_decl_tids.contains(td.key())) return;
    const name_id = table.internString(td.name());
    const empty: types.TypeInfo = switch (td) {
        .@"struct" => .{ .@"struct" = .{ .name = name_id, .fields = &.{} } },
        .@"enum" => .{ .@"enum" = .{ .name = name_id, .variants = &.{} } },
        .@"union" => .{ .@"union" = .{ .name = name_id, .fields = &.{} } },
        .@"error", .protocol, .open_set => return,
    };
    self.next_nominal_id += 1;
    table.type_decl_tids.put(td.key(), table.internNominal(empty, self.next_nominal_id)) catch @panic("out of memory");
}

/// A named type declaration reuses its per-author nominal slot on re-registration.
/// The first author (nominal_id == 0) adopts a forward stub; shadow authors keep
/// distinct slots keyed by declaration identity.
pub fn internNamedTypeDecl(self: *Lowering, ref: imports.RawDeclRef, name_id: types.StringId, info: types.TypeInfo, nominal_id: u32) TypeId {
    const table = &self.module.types;
    const decl_key: *const anyopaque = switch (ref) {
        inline else => |decl| @ptrCast(decl),
    };
    // Slot already recorded (re-registration, or a reserve-before-fields shadow
    // reservation) → reuse its slot + nominal id, refresh the body.
    if (table.type_decl_tids.get(decl_key)) |existing_id| {
        table.updatePreservingKey(existing_id, stampNominalId(info, nominalIdOf(table.get(existing_id))));
        return existing_id;
    }
    const own_id = if (nominal_id == 0 and refusesMetaDefinedName(self, ref, name_id)) blk: {
        self.next_nominal_id += 1;
        break :blk self.next_nominal_id;
    } else nominal_id;
    const id = if (own_id == 0)
        (existingFirstAuthorSlot(table, name_id, info) orelse table.internNominal(info, 0))
    else
        table.internNominal(info, own_id);
    const stamped = stampNominalId(info, own_id);
    // Adopting a wrong-kind stub needs a re-key, NOT the in-place
    // `updatePreservingKey` body-fill — whose kind-stability assert trips on
    // struct→enum/union/error.
    if (adoptsForwardStructStub(table.get(id), stamped) or adoptsDeclarePlaceholder(table.get(id), stamped))
        table.replaceKeyedInfo(id, stamped)
    else
        table.updatePreservingKey(id, stamped);
    table.type_decl_tids.put(decl_key, id) catch {};
    return id;
}

/// The slot a first author of `name_id` of the kind of `info` registers in,
/// when the slot exists before the author registers. A self / mutual `*Name`
/// field in an enum/union body, or a fn signature that names a type declared
/// later, leaves a STRUCT stub under `Name` (the stateless resolver has no kind
/// context, so `type_resolver.resolveNamed` always stubs a struct). A refused
/// `meta.define` leaves a `meta.declare` placeholder. Otherwise the slot is
/// the type of the author's kind and name at nominal id 0. Each is found by its
/// intern key, because another declaration's type of the name, such as an error
/// set another file declares, can hold the name's lowest index.
pub fn existingFirstAuthorSlot(table: *const types.TypeTable, name_id: types.StringId, info: types.TypeInfo) ?TypeId {
    if (adoptableForwardStub(table, name_id, info)) |stub| return stub;
    if (table.findInterned(.{ .@"enum" = .{ .name = name_id, .variants = &.{} } })) |held|
        if (adoptsDeclarePlaceholder(table.get(held), info)) return held;
    return table.findInterned(stampNominalId(info, 0));
}

/// The empty struct a reference to `name_id` interned while no type of that
/// name had registered, when a declaration of the kind of `info` adopts it. A
/// slot another declaration claims, such as a same-name struct shadow's
/// reservation, is that declaration's, and an empty struct a `meta.define`
/// filled is defined.
fn adoptableForwardStub(table: *const types.TypeTable, name_id: types.StringId, info: types.TypeInfo) ?TypeId {
    const stub = table.findInterned(.{ .@"struct" = .{ .name = name_id, .fields = &.{} } }) orelse return null;
    if (!adoptsForwardStructStub(table.get(stub), info)) return null;
    if (table.isDeclSlot(stub) or table.meta_defined.contains(stub)) return null;
    return stub;
}

/// True when a `meta.define` filled the type named `name_id`, which the
/// declaration `ref` registering under that name would re-define. The
/// declaration is refused where it is written, and the type keeps its
/// definition.
fn refusesMetaDefinedName(self: *Lowering, ref: imports.RawDeclRef, name_id: types.StringId) bool {
    const table = &self.module.types;
    const defined = table.findByName(name_id) orelse return false;
    if (!table.meta_defined.contains(defined)) return false;
    if (self.diagnostics) |d| {
        const span = if (self.declIdOf(ref)) |id| self.program_index.declaration(id).span else null;
        d.addFmt(.err, span, "'{s}' already has a definition, and a type cannot be re-defined", .{table.getString(name_id)});
    }
    return true;
}

/// TRUE when `existing` is a forward-reference STRUCT placeholder (empty
/// fields — the stateless resolver's stub for an as-yet-unregistered name) and
/// `incoming` is a NON-struct nominal (enum / union / error): the one case
/// where `internNamedTypeDecl` must re-key the slot
/// rather than fill its body in place. A struct adopting its own struct stub
/// is same-kind and stays on `updatePreservingKey`; a fresh-interned slot has
/// no stub to adopt.
pub fn adoptsForwardStructStub(existing: types.TypeInfo, incoming: types.TypeInfo) bool {
    if (existing != .@"struct" or existing.@"struct".fields.len != 0) return false;
    return switch (incoming) {
        .@"enum", .@"union", .@"error" => true,
        else => false,
    };
}

/// TRUE when `existing` is a `meta.declare` placeholder no `meta.define`
/// filled — the slot a refused define leaves under a declared name — and
/// `incoming` is not an enum, so taking the slot changes its key.
pub fn adoptsDeclarePlaceholder(existing: types.TypeInfo, incoming: types.TypeInfo) bool {
    return existing == .@"enum" and !existing.@"enum".defined and incoming != .@"enum";
}

/// The `nominal_id` to register a NAMED type author of `name_id` under. 0
/// unless `name_id` is authored as a named type by ≥2 distinct modules (a real
/// same-name shadow per the import facts): the FIRST source to register keeps
/// 0, each later source gets a fresh monotonic id. Gating on the import facts
/// keeps the single-author path at id 0 (byte-identical) even when one logical
/// type is re-registered from several `current_source_file` contexts. The
/// first source is recorded while the name still has one author, since a group
/// decided later can declare the second.
pub fn shadowNominalId(self: *Lowering, name_id: types.StringId) u32 {
    return self.authorNominalId(name_id, self.current_environment, self.current_source_file orelse self.main_file);
}

/// `shadowNominalId` for an author of `name_id` in `env` / `src`. Two scopes
/// of one file hold distinct environments and get distinct nominal ids.
pub fn authorNominalId(self: *Lowering, name_id: types.StringId, env: ?imports.EnvironmentId, src: ?[]const u8) u32 {
    const author: lower.NominalAuthor = .{ .environment = env, .source = src };
    const gop = self.nominal_name_authors.getOrPut(name_id) catch @panic("out of memory");
    if (!gop.found_existing) {
        gop.value_ptr.* = author;
        return 0;
    }
    if (gop.value_ptr.eql(author)) return 0;
    if (!self.nameHasMultipleTypeAuthors(self.module.types.getString(name_id))) return 0;
    self.next_nominal_id += 1;
    return self.next_nominal_id;
}

pub fn declIdentityName(self: *Lowering, name: []const u8, decl: *const anyopaque) []const u8 {
    if (self.decl_identity_first.get(name)) |first| {
        if (first == decl) return name;
    } else {
        const owned = self.alloc.dupe(u8, name) catch @panic("out of memory while keying declaration identity");
        self.decl_identity_first.put(owned, decl) catch @panic("out of memory while keying declaration identity");
        return name;
    }
    const gop = self.decl_identity_ids.getOrPut(decl) catch @panic("out of memory while keying declaration identity");
    if (!gop.found_existing) {
        self.next_decl_identity += 1;
        gop.value_ptr.* = self.next_decl_identity;
    }
    return std.fmt.allocPrint(self.alloc, "{s}__d{d}", .{ name, gop.value_ptr.* }) catch @panic("out of memory while keying declaration identity");
}

/// True when some module of the program declares `name` as a named type. A
/// generic struct or protocol names no type of its own, only its instances.
pub fn nameHasTypeAuthor(self: *Lowering, name: []const u8) bool {
    const table = self.program_index.decl_table orelse return false;
    var claims = table.claimsOf(name);
    while (claims.next()) |claim| {
        const ref = table.get(claim.id).ref orelse continue;
        const generic = switch (ref) {
            .struct_decl => |d| d.type_params.len > 0,
            .protocol_decl => |d| d.type_params.len > 0,
            else => false,
        };
        if (rawNamedTypePtr(ref) != null and !generic) return true;
    }
    return false;
}

pub fn nameHasMultipleTypeAuthors(self: *Lowering, name: []const u8) bool {
    const table = self.program_index.decl_table orelse return false;
    var first: ?imports.DeclId = null;
    var claims = table.claimsOf(name);
    while (claims.next()) |claim| {
        const ref = table.get(claim.id).ref orelse continue;
        if (rawNamedTypePtr(ref) == null) continue;
        if (first) |previous| {
            if (previous != claim.id) return true;
        } else first = claim.id;
    }
    return false;
}

/// The opaque decl-pointer identity of a NAMED-type `RawDeclRef`, or null when
/// the ref is not a named type (fn / value-const / namespace alias). Used to
/// de-dup same-name authors by decl identity.
pub fn rawNamedTypePtr(ref: resolver_mod.RawDeclRef) ?*const anyopaque {
    return switch (ref) {
        .struct_decl => |d| @ptrCast(d),
        .enum_decl => |d| @ptrCast(d),
        .union_decl => |d| @ptrCast(d),
        .error_set_decl => |d| @ptrCast(d),
        .protocol_decl => |d| @ptrCast(d),
        .open_set_decl => |d| @ptrCast(d),
        .runtime_class_decl => |d| @ptrCast(d),
        .fn_decl, .const_decl, .var_decl, .namespace_decl => null,
    };
}

/// Build an owned generic-struct template (type params, field names, field
/// type nodes) for `sd`, pinned to its declaring `source_file`. The returned
/// template is heap-owned via `self.alloc`; callers register it under a bare
/// or namespace-qualified key. Null on OOM.
pub fn buildGenericStructTemplate(self: *Lowering, sd: *const ast.StructDecl, source_file: ?[]const u8) ?StructTemplate {
    // Main-file top-level AST nodes are deliberately unstamped. Preserve the
    // declaration's real lookup authority instead of leaving a null template
    // to inherit an unrelated instantiation/facade context.
    const author_source = source_file orelse self.current_source_file orelse self.main_file;
    const owned_name = self.alloc.dupe(u8, sd.name) catch return null;

    const tps = self.alloc.alloc(TemplateParam, sd.type_params.len) catch return null;
    for (sd.type_params, 0..) |tp, i| {
        const is_type_param = tp.is_variadic or (if (tp.constraint.data == .type_expr) blk: {
            const cname = tp.constraint.data.type_expr.name;
            // "Type" or a protocol name → type param
            break :blk tp.constraint.data.type_expr.namesKind() or
                self.isProtocolConstraint(cname, author_source);
        } else false);
        tps[i] = .{
            .name = self.alloc.dupe(u8, tp.name) catch return null,
            // $T: Type, $T: Lerpable, $T: Type/Eq — all are type params.
            // `..$Ts: []Type` (variadic) is a type-pack param. Only value
            // params like $N: u32 are non-type.
            .is_type_param = is_type_param,
            .is_variadic = tp.is_variadic,
            // Capture a value param's declared type name (`$K: u32` →
            // "u32") so instantiation can range-check the folded arg.
            .value_type = if (!is_type_param and tp.constraint.data == .type_expr)
                (self.alloc.dupe(u8, tp.constraint.data.type_expr.name) catch null)
            else
                null,
        };
    }

    const fnames = self.alloc.alloc([]const u8, sd.field_names.len) catch return null;
    for (sd.field_names, 0..) |fn_str, i| {
        fnames[i] = self.alloc.dupe(u8, fn_str) catch return null;
    }

    // Field type nodes are *Node pointers into the AST; copy the slice of
    // pointers (the nodes themselves are heap-allocated).
    const ftype_nodes = self.alloc.dupe(?*const Node, sd.field_types) catch return null;

    return .{
        .name = owned_name,
        .type_params = tps,
        .field_names = fnames,
        .field_type_nodes = ftype_nodes,
        .source_file = author_source,
        .decl = sd,
    };
}

/// Select the generic struct template AUTHORED by namespace `alias`'s target
/// module (the `importer → alias → NamespaceTarget` edge), not the bare
/// last-wins `struct_template_map`. A qualified head `ns.Box(..)` must
/// instantiate ns's OWN `Box`, even when another module's same-name `Box` won
/// the bare map. Null when the alias is unknown in the current source or its
/// module authors no such generic struct — the caller then falls back to the
/// bare lookup.
pub fn qualifiedStructTemplate(self: *Lowering, alias: []const u8, member: []const u8) ?StructTemplate {
    const target = self.namespaceAliasTarget(alias, null) orelse return null;
    for (target.member_ids) |id| {
        const decl = self.program_index.declaration(id).node.?;
        // A top-level struct is authored either as a bare `struct_decl` node
        // or a `const_decl` whose value is one (`Box :: struct($T){...}`).
        const sd: *const ast.StructDecl = switch (decl.data) {
            .struct_decl => |*s| s,
            .const_decl => |cd| if (cd.value.data == .struct_decl) &cd.value.data.struct_decl else continue,
            else => continue,
        };
        if (!std.mem.eql(u8, sd.name, member)) continue;
        if (sd.type_params.len == 0) continue;
        return self.buildGenericStructTemplate(sd, decl.source_file orelse target.target_module_path);
    }
    return null;
}

/// TRUE iff `alias` is a KNOWN namespace in the current source but its target
/// module authors NO member named `member` at all. A qualified generic head
/// `a.Box(..)` whose namespace lacks `Box` must diagnose the missing member —
/// never silently fall back to the bare last-wins `struct_template_map` (which
/// would instantiate an unrelated module's same-name `Box`).
/// FALSE when `alias` is not a namespace at all (leave the caller's existing
/// non-namespace handling), or when the namespace DOES author `member` (a
/// generic struct → `qualifiedStructTemplate` already selected it; any other
/// kind → the type-fn / named-type arms handle it).
pub fn qualifiedMemberMissing(self: *Lowering, alias: []const u8, member: []const u8) bool {
    const target = self.namespaceAliasTarget(alias, null) orelse return false;
    for (target.member_ids) |id| {
        const decl = self.program_index.declaration(id).node.?;
        const dn = decl.data.declName() orelse continue;
        if (std.mem.eql(u8, dn, member)) return false;
    }
    return true;
}

/// The `*ConstDecl` a raw author wraps when it is a const ALIAS of another
/// name — `BoxAlias :: Box;` (identifier RHS) or `Box :: r.Box;` (namespace-
/// member RHS). Null for every other shape, including const-wrapped struct /
/// fn DEFINITIONS, which are authors in their own right.
fn constAliasOfRaw(ref: resolver_mod.RawDeclRef) ?*const ast.ConstDecl {
    return switch (ref) {
        .const_decl => |cd| switch (cd.value.data) {
            .identifier, .field_access => cd,
            else => null,
        },
        else => null,
    };
}

/// The single author of `name` as seen from `from` — own wins, else exactly
/// one flat-import author. Null when absent or when ≥2 flat authors compete
/// (the use site then diagnoses the unresolved head; no silent pick).
fn singleVisibleAuthor(self: *Lowering, name: []const u8, from: []const u8) ?resolver_mod.RawAuthor {
    var res = self.resolver();
    const set = res.collectVisibleAuthors(name, self.environmentForSource(from).?, .user_bare_flat);
    defer if (set.flat.len > 0) self.alloc.free(set.flat);
    if (set.own) |o| return o;
    if (set.flat.len == 1) return set.flat[0];
    return null;
}

/// Resolve `name`, as seen from `from`, to a generic-struct template by
/// following const ALIAS declarations. Entry for the head
/// selector's bare tail: the FIRST hop must be alias-shaped — a direct
/// struct author is the template map's business, never this path's. Each
/// hop resolves from the ALIAS AUTHOR's source, so visibility is the
/// author's, not the use site's (a consumer one flat hop from a facade
/// reaches the facade's `Box :: r.Box;` without seeing `r` itself).
pub fn aliasedStructTemplate(self: *Lowering, name: []const u8, from: []const u8) ?StructTemplate {
    const author = singleVisibleAuthor(self, name, from) orelse return null;
    if (constAliasOfRaw(author.raw) == null) return null;
    return followToTemplate(self, author);
}

/// One alias hop: a generic-struct author terminates the chain with its
/// rebuilt source-pinned template; an alias author recurses via
/// `followAliasChain`.
fn followToTemplate(self: *Lowering, author: resolver_mod.RawAuthor) ?StructTemplate {
    const terminal = followAliasChain(self, author) orelse return null;
    const sd = structDeclOfRaw(terminal.raw) orelse return null;
    if (sd.type_params.len == 0) return null;
    return self.buildGenericStructTemplate(sd, terminal.source);
}

/// Walk a chain of const ALIAS decls to its terminal author. Each hop
/// resolves the RHS from the hop AUTHOR's own source — a bare identifier
/// via the visible-author walk, `ns.X` through the author's namespace edge
/// into the target module's own member. A non-alias author terminates the
/// chain (callers unwrap it by domain: `structDeclOfRaw` / `fnDeclOfRaw`).
/// Any acyclic chain resolves — the walk is bounded by the finite set of
/// alias decls; a cycle (`A :: B; B :: A;`) is detected by declaration
/// identity, diagnosed once, and returns null.
pub fn followAliasChain(self: *Lowering, author: resolver_mod.RawAuthor) ?resolver_mod.RawAuthor {
    var visited: std.ArrayList(*const ast.ConstDecl) = .empty;
    defer visited.deinit(self.alloc);
    return followAliasChainVisiting(self, author, &visited);
}

/// `followAliasChain` over the walk's `visited` decls, shared with the walk of
/// an `S.f` hop's receiver so a cycle through that receiver is diagnosed too.
fn followAliasChainVisiting(self: *Lowering, author: resolver_mod.RawAuthor, visited: *std.ArrayList(*const ast.ConstDecl)) ?resolver_mod.RawAuthor {
    const saved_context = self.lexicalContext();
    defer self.restoreLexicalContext(saved_context);
    var cur = author;
    while (true) {
        self.setAuthorContext(cur.id);
        const cd = constAliasOfRaw(cur.raw) orelse return cur;
        for (visited.items, 0..) |seen, i| {
            if (seen == cd) {
                diagnoseAliasCycle(self, visited.items[i..]);
                return null;
            }
        }
        visited.append(self.alloc, cd) catch @panic("out of memory");
        cur = nameAuthorVisiting(self, cd.value, cur.source, visited) orelse return null;
    }
}

/// The single author a name spelling denotes from `source`: a bare identifier
/// via the visible-author walk, `ns.X` through `source`'s namespace edge into
/// the target module's own member, `S.f` as plain struct `S`'s method `f`.
/// Null when it selects no single author.
pub fn nameAuthor(self: *Lowering, node: *const Node, source: []const u8) ?resolver_mod.RawAuthor {
    var visited: std.ArrayList(*const ast.ConstDecl) = .empty;
    defer visited.deinit(self.alloc);
    return nameAuthorVisiting(self, node, source, &visited);
}

fn nameAuthorVisiting(self: *Lowering, node: *const Node, source: []const u8, visited: *std.ArrayList(*const ast.ConstDecl)) ?resolver_mod.RawAuthor {
    return switch (node.data) {
        .identifier => |id| singleVisibleAuthor(self, id.name, source),
        .field_access => |fa| blk: {
            const path = self.qualifiedTypeName(node) orelse break :blk null;
            defer self.alloc.free(path);
            break :blk switch (self.qualifiedMemberVerdictFrom(path, source)) {
                .selected => |sel| sel.author,
                .not_qualified => structMethodAuthor(self, fa.object, fa.field, source, visited),
                .missing, .ambiguous => null,
            };
        },
        else => null,
    };
}

fn structMethodAuthor(self: *Lowering, receiver: *const Node, method: []const u8, source: []const u8, visited: *std.ArrayList(*const ast.ConstDecl)) ?resolver_mod.RawAuthor {
    const head = nameAuthorVisiting(self, receiver, source, visited) orelse return null;
    const terminal = followAliasChainVisiting(self, head, visited) orelse return null;
    const sd = structDeclOfRaw(terminal.raw) orelse return null;
    if (sd.type_params.len > 0) return null;
    const fd = Lowering.structMethodFn(sd, method) orelse return null;
    return .{
        .id = self.program_index.internRef(.{ .fn_decl = fd }, self.environmentForSource(terminal.source)),
        .raw = .{ .fn_decl = fd },
        .source = terminal.source,
    };
}

/// Where an alias declaration is written: the file the `DeclTable` stamped as
/// its declarer and the offset of its name inside that file. Totally ordered,
/// with a file-less declaration after every located one.
const AliasDeclSite = struct {
    file: ?[]const u8,
    name_start: u32,

    fn precedes(self: AliasDeclSite, other: AliasDeclSite) bool {
        if (self.file) |mine| {
            const theirs = other.file orelse return true;
            switch (std.mem.order(u8, mine, theirs)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
        } else if (other.file != null) return false;
        return self.name_start < other.name_start;
    }
};

fn aliasDeclSite(self: *Lowering, cd: *const ast.ConstDecl) AliasDeclSite {
    const id = self.program_index.idForRef(.{ .const_decl = cd });
    return .{
        .file = if (id) |i| self.program_index.declaration(i).source else null,
        .name_start = cd.name_span.start,
    };
}

/// Report a const-alias cycle once. `cycle` is the closed loop's decls in
/// walk order (first element = re-visited decl). The head is the loop's
/// earliest declaration site, so the once-only key, the reported rotation and
/// the blamed span are the same for every entry point into the loop — each
/// member decl's own registration probe, plus any use-site probe — and the
/// span is rendered in the head's own declaring file.
fn diagnoseAliasCycle(self: *Lowering, cycle: []const *const ast.ConstDecl) void {
    const diags = self.diagnostics orelse return;
    var head: usize = 0;
    var head_site = aliasDeclSite(self, cycle[0]);
    for (cycle[1..], 1..) |cd, i| {
        const site = aliasDeclSite(self, cd);
        if (!site.precedes(head_site)) continue;
        head = i;
        head_site = site;
    }
    const gop = self.alias_cycle_diagnosed.getOrPut(@intFromPtr(cycle[head])) catch return;
    if (gop.found_existing) return;
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(self.alloc);
    for (0..cycle.len) |i| {
        names.appendSlice(self.alloc, cycle[(head + i) % cycle.len].name) catch @panic("out of memory");
        names.appendSlice(self.alloc, " -> ") catch @panic("out of memory");
    }
    names.appendSlice(self.alloc, cycle[head].name) catch @panic("out of memory");
    diags.addFmtInFile(.err, head_site.file, cycle[head].name_span, "alias cycle '{s}' can never resolve — point one of these at a real declaration", .{names.items});
}

/// The fn decl a const ALIAS chain terminates at, or null when `cd` is not
/// an alias of a function. Entry for fn-alias registration:
/// `cd` itself seeds the chain (it IS the first alias hop), `from` is its
/// declaring source.
pub fn aliasedFnDecl(self: *Lowering, cd: *const ast.ConstDecl, from: []const u8) ?*const ast.FnDecl {
    const terminal = followAliasChain(self, .{ .id = self.program_index.internRef(.{ .const_decl = cd }, self.environmentForSource(from)), .raw = .{ .const_decl = cd }, .source = from }) orelse return null;
    return Lowering.fnDeclOfRaw(terminal.raw);
}

fn visibleGenericStructDecl(self: *Lowering, name: []const u8) ?VisibleStructAuthor {
    if (self.emitting_default_context) return null;
    if (self.program_index.decl_table == null or self.program_index.flat_import_graph == null) return null;
    const from = self.current_source_file orelse return null;

    var res_walk = self.resolver();
    const set = res_walk.collectVisibleAuthors(name, self.environmentForSource(from).?, .user_bare_flat);
    defer if (set.flat.len > 0) self.alloc.free(set.flat);

    if (set.own) |own| {
        const sd = structDeclOfRaw(own.raw) orelse return null;
        if (sd.type_params.len == 0) return null;
        return .{ .sd = sd, .source = from };
    }

    var picked: ?*const ast.StructDecl = null;
    var picked_src: []const u8 = "";
    for (set.flat) |fa| {
        const sd = structDeclOfRaw(fa.raw) orelse continue;
        if (sd.type_params.len == 0) continue;
        if (picked != null) return null;
        picked = sd;
        picked_src = fa.source;
    }
    const sd = picked orelse return null;
    return .{ .sd = sd, .source = picked_src };
}

/// The bare-visible generic-struct author of `name` when its declaration
/// differs from the canonical entry in `struct_template`.
pub fn bareVisibleStructDecl(self: *Lowering, name: []const u8) ?VisibleStructAuthor {
    const canon = self.program_index.lookup(.struct_template, name) orelse return null;
    const v = visibleGenericStructDecl(self, name) orelse return null;
    if (v.sd == canon.decl) return null;
    return v;
}

/// The rebuilt, source-pinned generic struct TEMPLATE of the single bare-VISIBLE
/// author (`bareVisibleStructDecl`) — instantiate this INSTEAD of the global
/// last-wins map entry. Null under the same conditions `bareVisibleStructDecl`
/// returns null (caller keeps the global map, byte-identical).
pub fn bareVisibleStructTemplate(self: *Lowering, name: []const u8) ?StructTemplate {
    const v = self.bareVisibleStructDecl(name) orelse return null;
    return self.buildGenericStructTemplate(v.sd, v.source);
}

/// The template of a visible generic struct named `name` that `scanDecls` has
/// not registered yet. A declaration held on an undecided group stays deferred.
pub fn unregisteredGenericStructTemplate(self: *Lowering, name: []const u8) ?StructTemplate {
    const v = visibleGenericStructDecl(self, name) orelse return null;
    if (self.declIdOf(.{ .struct_decl = v.sd })) |id| if (self.held_decls.contains(id)) return null;
    return self.buildGenericStructTemplate(v.sd, v.source);
}

/// Instantiate a generic struct template and register the result under an
/// alias name (`Vec3 :: Vec(3, f32)` / `ABox :: a.Box(i64)`). Shared by the
/// `.call` and `.parameterized_type_expr` const-decl alias branches and the
/// qualified-head selection that precedes the bare `struct_template_map`
/// fallback in each.
/// The alias BINDS the instantiation's own TypeId — it does not mint a
/// second nominal type. `BufF :: Buffer(f32)` and `Buffer(f32)` are the same
/// interned type, so `@typeEq`, a `case BufF:` arm, `v.(BufF)`, and an
/// `impl … for BufF` head all agree with the instantiation spelling.
pub fn registerGenericStructAlias(self: *Lowering, cd: *const ast.ConstDecl, tmpl: *const StructTemplate, args: []const *const Node) void {
    const inst_id = self.instantiateGenericStruct(tmpl, args);
    if (self.module.types.get(inst_id) != .@"struct") return;
    // A generic-struct instantiation alias IS a type author: route it through
    // the unified writer so the bare-TYPE gate treats it like any other alias.
    self.putTypeAlias(self.declId(.{ .const_decl = cd }, self.current_source_file), cd.name, inst_id);
}

pub fn reserveStructLayout(self: *Lowering, sd: *const ast.StructDecl, source_file: ?[]const u8) TypeId {
    const table = &self.module.types;
    const decl_key: *const anyopaque = @ptrCast(sd);
    const name_id = table.internString(sd.name);
    const ty = table.type_decl_tids.get(decl_key) orelse blk: {
        const shadow_id = self.shadowNominalId(name_id);
        const nominal_id = if (shadow_id == 0 and refusesMetaDefinedName(self, .{ .struct_decl = sd }, name_id)) own: {
            self.next_nominal_id += 1;
            break :own self.next_nominal_id;
        } else shadow_id;
        const id = table.internNominal(.{ .@"struct" = .{ .name = name_id, .fields = &.{} } }, nominal_id);
        table.type_decl_tids.put(decl_key, id) catch @panic("out of memory");
        break :blk id;
    };
    if (!self.plain_struct_authors.contains(ty) and !self.pending_struct_layouts.contains(ty)) {
        self.pending_struct_layouts.put(ty, .{ .author = .{
            .decl = sd,
            .source = source_file orelse self.current_source_file,
        } }) catch @panic("out of memory");
    }
    return ty;
}

pub fn registerStructDecl(self: *Lowering, sd: *const ast.StructDecl, source_file: ?[]const u8) void {
    const table = &self.module.types;
    const name_id = table.internString(sd.name);

    // Generic structs: store as owned template, don't resolve fields yet
    if (sd.type_params.len > 0) {
        // A generic open-set member keeps its set's layout open: the template has
        // no layout, and every instantiation the program spells is another member.
        if (sd.open_variant_of) |head| self.noteOpenSetGenericMember(sd, head, source_file);
        const tmpl = self.buildGenericStructTemplate(sd, source_file) orelse return;
        self.program_index.put(.struct_template, self.declId(.{ .struct_decl = sd }, source_file), tmpl.name, tmpl);

        for (sd.methods) |method_node| {
            if (method_node.data == .fn_decl) {
                const method_fd = &method_node.data.fn_decl;
                // A `@set` accessor registers under `name$set` so it never
                // clobbers a same-name `@get` (issue: get+set coexistence).
                const eff = self.accessorEffName(method_fd);
                const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ sd.name, eff }) catch continue;
                self.program_index.registerFunction(qualified, method_fd, self.functionEnvironment(method_fd));
            }
        }
        return;
    }

    const saved_source = self.lexicalContext();
    self.setCurrentEnvironment(self.declarationEnvironment(.{ .struct_decl = sd }, source_file));
    defer self.restoreLexicalContext(saved_source);
    const struct_ty = self.reserveStructLayout(sd, self.current_source_file);
    self.pending_struct_layouts.put(struct_ty, .{
        .author = .{ .decl = sd, .source = self.current_source_file },
        .state = .resolving,
    }) catch @panic("out of memory");
    defer _ = self.pending_struct_layouts.remove(struct_ty);
    const layout = type_bridge.buildStructLayout(sd, table, self) orelse return;
    if (layout.inferred != .none) checkInferredFields(self, &.{struct_ty}, sd, layout);
    for (layout.fields, layout.explicit_members) |field, member| {
        const i = member orelse continue;
        const node = sd.field_types[i] orelse continue;
        _ = self.rejectMultiReturnValueType(node, "field");
        _ = self.refuseValuelessProtocol(field.ty, node.span, "declare a field of type");
        _ = self.refuseCursorEscape(field.ty, node.span, "declare a field of type");
        _ = self.refuseCursorSignature(field.ty, node.span);
        if (!field.ty.isBuiltin()) self.qualifyAnonType(table, field.ty, sd.name, sd.field_names[i]);
    }

    // The C-variadic cursor carries the target's `va_list` storage. Substituting
    // it HERE, where the declaration's own fields would land, is what gives the
    // type its size and alignment while leaving the sx surface empty: nothing
    // downstream — layout, ABI classification, the local's alloca — needs a
    // second notion of what a cursor is.
    const layout_fields = if (cvariadic.isCursorDecl(sd)) self.cursorStorageFields() else layout.fields;

    const info: types.TypeInfo = .{ .@"struct" = .{ .name = name_id, .fields = layout_fields } };
    table.updatePreservingKey(struct_ty, stampNominalId(info, nominalIdOf(table.get(struct_ty))));
    // Couple the nominal layout identity to its authoring declaration. Method
    // calls must select through this TypeId-keyed provenance, never through the
    // process-global `StructName.method` spelling.
    self.plain_struct_authors.put(struct_ty, .{ .decl = sd, .source = source_file orelse self.current_source_file }) catch @panic("out of memory");

    self.recordStructDefaults(struct_ty, layout.defaults);

    // Register struct methods as StructName.method in fn_ast_map
    for (sd.methods) |method_node| {
        if (method_node.data == .fn_decl) {
            const method_fd = &method_node.data.fn_decl;
            // Build qualified name: StructName.method. A `@set` accessor uses
            // its `name$set` effective name so a get+set pair keeps two distinct
            // fn_ast_map slots and two distinct FuncId stubs (coexistence).
            const eff = self.accessorEffName(method_fd);
            const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ sd.name, eff }) catch continue;
            // The function table resolves the first stub by name. Keep the
            // compatibility AST map coherent with that first author; every
            // later same-name method remains reachable through its decl-
            // identity `fn_decl_fids` slot and nominal author dispatch.
            if (!self.program_index.contains(.function, qualified))
                self.program_index.registerFunction(qualified, method_fd, self.functionEnvironment(method_fd));
            // Declare extern stub (body is lowered lazily on demand)
            self.declareFunction(method_fd, qualified);
        }
    }

    // Register struct-level constants (e.g., GRAVITY :f32: 9.81) — keyed by
    // the concrete TypeId (authoritative) and by the
    // "Struct.CONST" spelling (fallback for heads with no nominal identity;
    // last-wins across same-name authors).
    for (sd.constants) |const_node| {
        if (const_node.data == .const_decl) {
            const cd = const_node.data.const_decl;
            const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ sd.name, cd.name }) catch continue;
            const ty: ?TypeId = if (cd.type_annotation) |ta| self.resolveType(ta) else null;
            const info_entry: Lowering.StructConstInfo = .{ .value = cd.value, .ty = ty, .owner = struct_ty };
            self.struct_const_by_tid.put(.{ .ty = struct_ty, .name = table.internString(cd.name) }, info_entry) catch {};
            self.struct_const_map.put(qualified, info_entry) catch {};
        }
    }
}

/// The declaration of a struct holding a `name := value;` field whose default
/// had no type where its layout was built, the lexical context that layout
/// was built in, and the declared member and the default of each of its
/// fields.
pub const UntypedFields = struct {
    decl: ast.StructDecl,
    context: Lowering.LexicalContext,
    members: []const ?usize,
    defaults: []const ?*const Node,
    /// How many of its fields have no type yet.
    untyped: usize,
    /// Whether its fields are being typed: a default that reaches its own
    /// struct finds it waiting.
    typing: bool = false,
};

/// A `name := value;` field left with no type by a default that reports
/// nothing of its own: it reads another declaration that has none.
pub const UnexplainedField = struct {
    context: Lowering.LexicalContext,
    name: []const u8,
    span: ast.Span,
};

/// Check the `name := value;` fields of `layout`, just built from `sd` for
/// each of `ids`, in the lexical context it was built in. Until
/// `settleFieldTypes` runs, a field whose default has no type yet leaves the
/// struct waiting for it; from there it is refused.
pub fn checkInferredFields(self: *Lowering, ids: []const TypeId, sd: *const ast.StructDecl, layout: type_bridge.StructLayout) void {
    var untyped: usize = 0;
    for (layout.fields, layout.explicit_members) |field, member| {
        const i = member orelse continue;
        if (sd.field_types[i] != null) continue;
        if (field.ty != .unresolved) {
            checkInferredField(self, sd, i, field.ty);
        } else if (!self.field_types_settled) {
            untyped += 1;
        } else if (!explainUntypedField(self, sd, i)) refuseTypelessDefault(self, sd, i);
    }
    if (untyped == 0) return;
    for (ids) |ty| self.untyped_field_structs.put(self.alloc, ty, .{
        .decl = sd.*,
        .context = self.lexicalContext(),
        .members = layout.explicit_members,
        .defaults = layout.defaults,
        .untyped = untyped,
    }) catch @panic("out of memory");
}

/// Refuse field `i` of `sd`, written `name := value;`, when its default
/// gave it a type no field holds.
fn checkInferredField(self: *Lowering, sd: *const ast.StructDecl, i: usize, ty: TypeId) void {
    const default = sd.field_defaults[i].?;
    if (ty == .void) return refuseTypelessDefault(self, sd, i);
    _ = self.refuseValuelessProtocol(ty, default.span, "declare a field of type");
    _ = self.refuseCursorEscape(ty, default.span, "declare a field of type");
    _ = self.refuseCursorSignature(ty, default.span);
}

/// The name-to-default span of field `i` of `sd`.
fn inferredFieldSpan(sd: *const ast.StructDecl, i: usize) ast.Span {
    return .{ .start = sd.field_name_starts[i], .end = sd.field_defaults[i].?.span.end };
}

/// Refuse field `i` of `sd`, whose default has no type of its own.
fn refuseTypelessDefault(self: *Lowering, sd: *const ast.StructDecl, i: usize) void {
    refuseTypelessField(self, sd.field_names[i], inferredFieldSpan(sd, i));
}

fn refuseTypelessField(self: *Lowering, name: []const u8, span: ast.Span) void {
    const d = self.diagnostics orelse return;
    const id = d.addFmtId(.err, span, "field '{s}' has no type: its default has none of its own", .{name});
    d.addHelpFmt(id, span, null, "write the field's type: '{s}: Type = …'", .{name});
    self.untyped_field_refused = true;
}

/// Report why the default of field `i` of `sd` was given no type; false when
/// nothing of its own explains it. A default that takes its type from its
/// destination has none; any other is lowered, to report what its expression
/// does not resolve.
fn explainUntypedField(self: *Lowering, sd: *const ast.StructDecl, i: usize) bool {
    const default = sd.field_defaults[i].?;
    switch (default.data) {
        .null_literal, .undef_literal, .default_value, .enum_literal => {
            refuseTypelessDefault(self, sd, i);
            return true;
        },
        else => {},
    }
    const d = self.diagnostics orelse return true;
    const errors = d.errorCount();
    const saved_scope = self.scope;
    self.scope = null;
    _ = self.createComptimeFunction(sd.field_names[i], .ordinary, default, .void);
    self.scope = saved_scope;
    self.untyped_field_refused = true;
    return d.errorCount() != errors;
}

/// Refuse each field that ended the scan with no type and nothing to explain
/// it, when no other declaration reported why.
pub fn refuseUnexplainedFields(self: *Lowering) void {
    const d = self.diagnostics orelse return;
    if (self.unexplained_fields.items.len == 0 or d.hasErrors()) return;
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    for (self.unexplained_fields.items) |field| {
        self.restoreLexicalContext(field.context);
        refuseTypelessField(self, field.name, field.span);
    }
}

/// Type each waiting `name := value;` field whose default has a type by now,
/// in rounds: a field typed from another waiting struct's field takes a
/// further one. True when a field took its type.
pub fn typeWaitingFields(self: *Lowering) bool {
    if (self.untyped_field_structs.count() == 0) return false;
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    var typed_any = false;
    var typed = true;
    while (typed) {
        typed = false;
        // A default's typing builds layouts, which adds waiting structs.
        var i: usize = 0;
        while (i < self.untyped_field_structs.count()) : (i += 1)
            typed = typeUntypedFields(self, i, .wait) or typed;
        typed_any = typed_any or typed;
    }
    return typed_any;
}

/// Refuse each `name := value;` field that still has no type. Every
/// declaration is registered, the context is assembled and the globals are
/// typed, so a default that has a type has given it.
pub fn settleFieldTypes(self: *Lowering) void {
    self.field_types_settled = true;
    if (self.untyped_field_structs.count() == 0) return;
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    var i: usize = 0;
    while (i < self.untyped_field_structs.count()) : (i += 1)
        _ = typeUntypedFields(self, i, .refuse);
    self.untyped_field_structs.clearRetainingCapacity();
}

/// Type the fields of waiting struct `index` that have no type yet; true
/// when one took its type. `.refuse` refuses each that still has none.
fn typeUntypedFields(self: *Lowering, index: usize, untyped: enum { wait, refuse }) bool {
    const table = &self.module.types;
    const struct_ty = self.untyped_field_structs.keys()[index];
    const w = self.untyped_field_structs.values()[index];
    if (w.untyped == 0 or w.typing) return false;
    self.untyped_field_structs.values()[index].typing = true;
    self.restoreLexicalContext(w.context);
    const pin = Lowering.SubstitutionPin.enter(self, self.memberSubstitution(struct_ty));
    defer pin.restore();
    var info = table.get(struct_ty);
    const fields = self.alloc.dupe(types.TypeInfo.StructInfo.Field, info.@"struct".fields) catch @panic("out of memory");
    var typed = false;
    var waiting: usize = 0;
    for (fields, w.members) |*field, member| {
        const i = member orelse continue;
        if (w.decl.field_types[i] != null or field.ty != .unresolved) continue;
        const ty = self.defaultType(w.decl.field_defaults[i].?) orelse {
            if (untyped == .refuse and !explainUntypedField(self, &w.decl, i)) self.unexplained_fields.append(self.alloc, .{
                .context = w.context,
                .name = w.decl.field_names[i],
                .span = inferredFieldSpan(&w.decl, i),
            }) catch @panic("out of memory");
            waiting += 1;
            continue;
        };
        checkInferredField(self, &w.decl, i, ty);
        field.ty = ty;
        typed = true;
    }
    const entry = &self.untyped_field_structs.values()[index];
    entry.typing = false;
    entry.untyped = waiting;
    if (!typed) return false;
    info.@"struct".fields = fields;
    table.updatePreservingKey(struct_ty, info);
    if (waiting == 0 and std.mem.eql(u8, w.decl.name, "__anon")) table.shapeUntypedAnon(struct_ty, fields, w.defaults);
    return true;
}

/// The struct a value of `ty` holds one of whose `name := value;` fields
/// has no type yet.
fn waitingStruct(self: *Lowering, ty: TypeId) ?TypeId {
    var entered: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer entered.deinit(self.alloc);
    return waitingStructAmong(self, ty, &entered);
}

/// `entered` holds the nominal types the walk has reached: a type can hold
/// itself by value until `checkInfiniteSize` runs.
fn waitingStructAmong(self: *Lowering, ty: TypeId, entered: *std.AutoHashMapUnmanaged(TypeId, void)) ?TypeId {
    if (ty.isBuiltin()) return null;
    switch (self.module.types.get(ty)) {
        .@"struct" => |s| {
            if (self.untyped_field_structs.get(ty)) |w| if (w.untyped != 0) return ty;
            if (!enter(self, entered, ty)) return null;
            for (s.fields) |f| if (waitingStructAmong(self, f.ty, entered)) |held| return held;
        },
        .array => |a| return waitingStructAmong(self, a.element, entered),
        .optional => |o| return waitingStructAmong(self, o.child, entered),
        .@"union" => |u| {
            if (!enter(self, entered, ty)) return null;
            for (u.fields) |f| if (waitingStructAmong(self, f.ty, entered)) |held| return held;
        },
        .@"enum" => |e| {
            if (!e.hasPayload() or !enter(self, entered, ty)) return null;
            for (e.variants) |v| if (waitingStructAmong(self, v.payload, entered)) |held| return held;
        },
        else => {},
    }
    return null;
}

/// Whether `ty` joins `entered` now.
fn enter(self: *Lowering, entered: *std.AutoHashMapUnmanaged(TypeId, void), ty: TypeId) bool {
    const slot = entered.getOrPut(self.alloc, ty) catch @panic("out of memory");
    return !slot.found_existing;
}

/// Whether a value of `ty` holds a struct one of whose `name := value;`
/// fields has no type yet.
pub fn holdsUntypedField(self: *Lowering, ty: TypeId) bool {
    return self.untyped_field_structs.count() != 0 and waitingStruct(self, ty) != null;
}

/// A layout query on `ty` written at `span`: the waiting fields it holds are
/// typed first, and a query on one that still has no type is refused.
pub fn settleLayout(self: *Lowering, ty: TypeId, span: ast.Span) void {
    if (!holdsUntypedField(self, ty)) return;
    self.assembleContextEarly();
    _ = typeWaitingFields(self);
    const struct_ty = waitingStruct(self, ty) orelse return;
    const d = self.diagnostics orelse return;
    const info = self.module.types.get(struct_ty).@"struct";
    const name = for (info.fields) |f| {
        if (f.ty == .unresolved) break self.module.types.getString(f.name);
    } else return;
    const id = d.addFmtId(.err, span, "the layout of '{s}' is not final here: its field '{s}' has no type yet", .{ self.formatTypeName(struct_ty), name });
    d.addHelpFmt(id, span, null, "write the field's type: '{s}: Type = …'", .{name});
}

/// A struct body declares fields, methods and value constants; a constant
/// whose value is a type is refused at its name.
pub fn refuseTypeMembers(self: *Lowering, sd: *const ast.StructDecl) void {
    const d = self.diagnostics orelse return;
    for (sd.constants) |node| {
        const cd = &node.data.const_decl;
        if (!denotesType(self, cd.value, sd.type_params)) continue;
        d.addFmt(.err, cd.name_span, "'{s}' is a type; a struct body declares fields, methods and value constants", .{cd.name});
    }
}

fn denotesType(self: *Lowering, value: *const Node, type_params: []const ast.StructTypeParam) bool {
    switch (value.data) {
        .struct_decl,
        .enum_decl,
        .union_decl,
        .error_set_decl,
        .tuple_type_expr,
        .array_type_expr,
        .slice_type_expr,
        .optional_type_expr,
        .pointer_type_expr,
        .many_pointer_type_expr,
        .function_type_expr,
        .closure_type_expr,
        .parameterized_type_expr,
        => return true,
        .identifier => |id| for (type_params) |tp| {
            if (std.mem.eql(u8, tp.name, id.name)) return self.genericResolver().bindsTypeArgument(tp, self.current_source_file);
        },
        // `P :: *T` parses as address_of; a `::` constant has no comptime address.
        .unary_op => |u| if (u.op == .address_of) return denotesType(self, u.operand, type_params),
        else => {},
    }
    return self.inferExprType(value) == .type_value;
}

/// Register a top-level ENUM decl under a per-decl nominal identity — the
/// enum twin of `registerStructDecl`. A GENUINE same-name shadow already
/// reserved its DISTINCT slot up-front in `scanDecls` (the first at id 0, the
/// rest at nonzero ids), so a forward / self / mutual reference to the shadow
/// name already bound to ITS nominal TypeId via `type_decl_tids`: reuse that
/// reserved id. A single-author name (or one over-counted by the raw facts but
/// not a genuine scanned shadow) is NOT reserved — it keeps id 0 and the
/// post-build registration. The body is built once by
/// the shared `type_bridge.buildEnumInfo`; `internNamedTypeDecl` interns it under
/// the computed nominal id and records `decl_key → TypeId` so `namedRefTid`
/// resolves bare references to this exact author.
pub fn registerEnumDecl(self: *Lowering, ed: *const ast.EnumDecl) void {
    const table = &self.module.types;
    const name_id = table.internString(ed.name);
    const decl_key: *const anyopaque = @ptrCast(ed);
    const nominal_id: u32 = if (table.type_decl_tids.get(decl_key)) |id| nominalIdOf(table.get(id)) else self.shadowNominalId(name_id);
    // Pass `self` (the visibility-aware `Lowering` resolver) as the `inner`
    // recursion hook — the same seam `resolveCompound` uses — so a payload type
    // NAME resolves in the enum's OWN module visibility context (own author wins
    // over a namespaced same-name import), not via a global `findByName`
    // first-match.
    const info = type_bridge.buildEnumInfo(ed, table, self);
    self.refuseIllegalElseMember(ed, info.@"enum");
    self.refuseIllegalTags(ed, info.@"enum");
    const id = self.internNamedTypeDecl(.{ .enum_decl = ed }, name_id, info, nominal_id);
    self.recordVariantDefaults(id, ed.variant_defaults);
}

/// The declared `else` member the bridge recorded nowhere: the enum carries
/// payloads, states a layout, or has a non-integer backing type.
pub fn refuseIllegalElseMember(self: *Lowering, ed: *const ast.EnumDecl, e: types.TypeInfo.EnumInfo) void {
    const name = ed.else_name orelse return;
    if (e.else_member != null) return;
    if (self.diagnostics) |d| {
        const span = ast.Span{ .start = ed.else_name_start, .end = ed.else_name_start + @as(u32, @intCast(name.len)) };
        d.addFmt(.err, span, "'else' member can only be used for integer enums", .{});
    }
}

/// A stated tag that is not a literal, or else two members with one tag: the
/// later member is the error, the holder the note.
pub fn refuseIllegalTags(self: *Lowering, ed: *const ast.EnumDecl, e: types.TypeInfo.EnumInfo) void {
    const d = self.diagnostics orelse return;
    var unread = false;
    for (ed.variant_values) |vv| if (vv) |node| if (type_bridge.enumVariantConst(node) == null) {
        d.addFmt(.err, node.span, "an enum tag is an integer or char literal", .{});
        unread = true;
    };
    if (unread) return;
    const vals = e.values orelse return;
    const table = &self.module.types;
    for (vals, 0..) |tag, i| {
        const word = tagWord(table, e.tag_type, tag);
        for (vals[0..i], 0..) |held, j| {
            if (tagWord(table, e.tag_type, held) != word) continue;
            const id = d.addFmtId(.err, memberSpan(ed, i), "tag {d} already used", .{word});
            d.addNoteFmt(id, memberSpan(ed, j), "by '{s}'", .{ed.variant_names[j]});
            break;
        }
    }
}

/// The tag as the backing word stores it: the low bits of the type's width,
/// read back with the type's signedness.
fn tagWord(table: *const types.TypeTable, tag_ty: TypeId, tag: i64) i64 {
    const bits: u7 = @intCast(8 * table.typeSizeBytes(tag_ty));
    if (bits >= 64) return tag;
    const low: u64 = @as(u64, @bitCast(tag)) & ((@as(u64, 1) << @intCast(bits)) - 1);
    if (table.isUnsignedInt(tag_ty)) return @intCast(low);
    const shift: u6 = @intCast(64 - bits);
    return @as(i64, @bitCast(low << shift)) >> shift;
}

fn memberSpan(ed: *const ast.EnumDecl, i: usize) ast.Span {
    const start = ed.variant_name_starts[i];
    return .{ .start = start, .end = start + @as(u32, @intCast(ed.variant_names[i].len)) };
}

/// Register a top-level UNION decl under a per-decl nominal identity — the
/// union twin of `registerEnumDecl` / `registerStructDecl`.
pub fn registerUnionDecl(self: *Lowering, ud: *const ast.UnionDecl) void {
    const table = &self.module.types;
    const name_id = table.internString(ud.name);
    const decl_key: *const anyopaque = @ptrCast(ud);
    const nominal_id: u32 = if (table.type_decl_tids.get(decl_key)) |id| nominalIdOf(table.get(id)) else self.shadowNominalId(name_id);
    // `self` as the visibility-aware `inner` hook — see `registerEnumDecl`.
    const info = type_bridge.buildUnionInfo(ud, table, self);
    _ = self.internNamedTypeDecl(.{ .union_decl = ud }, name_id, info, nominal_id);
}

/// Rename an __anon type to a qualified name: ParentStruct.field_name
/// Also renames variant payload struct types from __anon.X to ParentStruct.field_name.X
pub fn qualifyAnonType(self: *Lowering, table: *types.TypeTable, ty: TypeId, parent_name: []const u8, field_name: []const u8) void {
    const ti = table.get(ty);
    switch (ti) {
        .@"union" => |u| {
            const old_name = table.getString(u.name);
            if (!std.mem.eql(u8, old_name, "__anon")) return;
            const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ parent_name, field_name }) catch return;
            const qname_id = table.internString(qualified);
            table.replaceKeyedInfo(ty, .{ .@"union" = .{ .name = qname_id, .fields = u.fields } });
        },
        .@"enum" => |e| {
            const old_name = table.getString(e.name);
            if (!std.mem.eql(u8, old_name, "__anon")) return;
            const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ parent_name, field_name }) catch return;
            const qname_id = table.internString(qualified);
            // Rename variant payload structs: __anon.X → ParentStruct.field.X
            for (e.variants) |v| {
                if (!v.payload.isBuiltin()) {
                    const finfo = table.get(v.payload);
                    if (finfo == .@"struct") {
                        const sname = table.getString(finfo.@"struct".name);
                        if (std.mem.startsWith(u8, sname, "__anon.")) {
                            const suffix = sname["__anon".len..]; // .VariantName
                            const sq = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ qualified, suffix }) catch continue;
                            const sq_id = table.internString(sq);
                            table.replaceKeyedInfo(v.payload, .{ .@"struct" = .{ .name = sq_id, .fields = finfo.@"struct".fields } });
                        }
                    }
                }
            }
            var renamed = e;
            renamed.name = qname_id;
            table.replaceKeyedInfo(ty, .{ .@"enum" = renamed });
        },
        .@"struct" => |s| {
            const old_name = table.getString(s.name);
            if (!std.mem.eql(u8, old_name, "__anon")) return;
            const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ parent_name, field_name }) catch return;
            const qname_id = table.internString(qualified);
            table.replaceKeyedInfo(ty, .{ .@"struct" = .{ .name = qname_id, .fields = s.fields } });
        },
        else => {},
    }
}
