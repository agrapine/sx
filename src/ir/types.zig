const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");

/// The contract name of the C-variadic cursor type, `@` included.
pub const cvariadic_cursor = "@VaList";

// ── TypeId ──────────────────────────────────────────────────────────────
// Construction handle into TypeTable; language equality uses TypeTable.sameType.

pub const TypeId = enum(u32) {
    // Builtin slots 0–17.
    /// Resolution failed (e.g. an unannotated param whose type was never
    /// inferred from context). A dedicated sentinel — never a legitimate
    /// result — so downstream `== .void`/`== .i64` checks can't silently
    /// swallow it. Must never reach codegen; sizeOf/toLLVMType panic on it.
    ///
    /// Deliberately slot 0: a zero-initialised or forgotten `TypeId` (the most
    /// common accidental value) thus reads as `.unresolved` and trips the
    /// tripwire, rather than silently masquerading as `.void`.
    unresolved = 0,
    bool = 1,
    i8 = 2,
    i16 = 3,
    i32 = 4,
    i64 = 5,
    u8 = 6,
    u16 = 7,
    u32 = 8,
    u64 = 9,
    f32 = 10,
    f64 = 11,
    string = 12, // []u8
    any = 13,
    noreturn = 14,
    isize = 15,
    usize = 16,
    void = 17,
    string_z = 18, // [:0]u8
    /// A comptime `Type` VALUE — an 8-byte handle (a `TypeId` stored in a word),
    /// DISTINCT from `.any`. A `Type` value is the reified type itself
    /// (`reflect`/`const_type`/the comptime compiler-API), not a boxed Any. It used
    /// to share `.any`'s slot, but `.any` is a 16-byte `{tag,value}` box (variadic
    /// any), so a `Type` stored in an aggregate was sized 16B while the value is 8B
    /// — which blocked the comptime VM. Its own slot fixes the size and
    /// keeps every downstream `== .any`/`switch` check from conflating the two.
    type_value = 19,
    _, // user-defined types start at `first_user` (slots 20–99 reserved for future builtins)

    /// User-defined types start here. Builtins occupy 0–18 (plus `type_value` at
    /// 19); slots 20–99 are RESERVED headroom so adding a new builtin doesn't
    /// renumber every user type (which would churn every `sx ir` snapshot in the
    /// corpus). The `TypeTable` pads its `infos` array out to this index with the
    /// `unresolved` tripwire so an accidental reference to a reserved slot panics
    /// rather than silently aliasing a real type.
    pub const first_user: u32 = 100;

    pub fn index(self: TypeId) u32 {
        return @intFromEnum(self);
    }

    pub fn fromIndex(i: u32) TypeId {
        return @enumFromInt(i);
    }

    pub fn isBuiltin(self: TypeId) bool {
        return self.index() < first_user;
    }
};

// ── Integer layout ──────────────────────────────────────────────────────

/// The widest integer the language forms.
pub const max_int_width: u8 = 64;

/// Bit width in 1–64 and signedness of an integer type. `usize`/`isize` report
/// the target pointer width and remain distinct TypeIds from the matching `uN`/`iN`.
pub const IntLayout = struct {
    width: u8,
    signed: bool,

    pub fn normalize(self: IntLayout, raw: u64) u64 {
        const shift: u6 = @intCast(64 - self.width);
        const low = raw << shift;
        return if (self.signed) @bitCast(@as(i64, @bitCast(low)) >> shift) else low >> shift;
    }

    /// How `raw` sits in storage: its low `width` bits, every spare bit clear.
    pub fn storageWord(self: IntLayout, raw: u64) u64 {
        return (IntLayout{ .width = self.width, .signed = false }).normalize(raw);
    }

    /// The layout's `.min`/`.max` as a raw two's-complement `i64` bit pattern.
    /// `u64.max` (18446744073709551615) exceeds `i64`, so it comes back as the
    /// all-ones pattern (`-1`); the caller pairs it with the unsigned `TypeId`
    /// so no signed path re-signs it.
    pub fn limit(self: IntLayout, want_max: bool) i64 {
        if (self.signed) {
            const half: u64 = @as(u64, 1) << @intCast(self.width - 1); // 2^(width-1)
            return if (want_max) @bitCast(half - 1) else @bitCast(0 -% half);
        }
        if (!want_max) return 0;
        const lead: u6 = @intCast(64 - self.width);
        return @bitCast((~@as(u64, 0)) >> lead); // 2^width - 1
    }

    /// The integer the normalized word `raw` holds.
    pub fn int(self: IntLayout, raw: u64) i128 {
        return if (self.signed) @as(i64, @bitCast(raw)) else raw;
    }

    /// The layout's `.min`/`.max` as an exact integer.
    pub fn bound(self: IntLayout, want_max: bool) i128 {
        return self.int(@bitCast(self.limit(want_max)));
    }

    /// The normalized word of `value` truncated toward zero, or null when
    /// `value` is NaN or its truncation is outside the layout.
    pub fn truncFloat(self: IntLayout, value: f64) ?u64 {
        const t = @trunc(value);
        const min: f64 = @floatFromInt(self.bound(false));
        const past_max: f64 = @floatFromInt(self.bound(true) + 1);
        if (!(t >= min and t < past_max)) return null;
        const n: i128 = @intFromFloat(t);
        return @truncate(@as(u128, @bitCast(n)));
    }

    /// The `@int(N, .signed)` constructor spelling.
    pub fn format(self: IntLayout, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("@int({d}, .{s})", .{ self.width, if (self.signed) "signed" else "unsigned" });
    }
};

/// How `?child` marks null.
pub const OptionalShape = enum(u8) {
    /// `{ child, i1 }`: a has_value byte follows the payload.
    flag,
    /// The child's own leading pointer word is null.
    pointer_word,
    /// An integer narrower than its storage word: a present word holds the
    /// payload's bits with every spare bit clear, and null sets its high bit.
    high_bit,
    /// A slice: the slice's own bytes, null when the pointer is null and the
    /// length has its high bit set. A slice with no storage has length 0, so
    /// no slice holds that state.
    slice,
};

/// The reserved integer spellings and the layout each names.
const int_aliases = [_]struct { name: []const u8, layout: IntLayout }{
    .{ .name = "i8", .layout = .{ .width = 8, .signed = true } },
    .{ .name = "i16", .layout = .{ .width = 16, .signed = true } },
    .{ .name = "i32", .layout = .{ .width = 32, .signed = true } },
    .{ .name = "i64", .layout = .{ .width = 64, .signed = true } },
    .{ .name = "u8", .layout = .{ .width = 8, .signed = false } },
    .{ .name = "u16", .layout = .{ .width = 16, .signed = false } },
    .{ .name = "u32", .layout = .{ .width = 32, .signed = false } },
    .{ .name = "u64", .layout = .{ .width = 64, .signed = false } },
};

/// A reserved integer spelling → its layout, else null.
pub fn lookupIntAlias(name: []const u8) ?IntLayout {
    for (int_aliases) |a| if (std.mem.eql(u8, name, a.name)) return a.layout;
    return null;
}

/// The builtin slot an integer of this shape occupies, or null when the width
/// has no reserved spelling and must be interned into a user slot.
pub fn canonicalInt(width: u8, signed: bool) ?TypeId {
    return switch (width) {
        8 => if (signed) .i8 else .u8,
        16 => if (signed) .i16 else .u16,
        32 => if (signed) .i32 else .u32,
        64 => if (signed) .i64 else .u64,
        else => null,
    };
}

/// `value` as a value of the float type `ty`, rounded once to `ty`.
pub fn floatFromInt(value: i128, ty: TypeId) f64 {
    return if (ty == .f32) @as(f32, @floatFromInt(value)) else @floatFromInt(value);
}

/// A float spelled in the shorter of its decimal and scientific forms.
pub const FloatText = struct {
    value: f64,

    pub fn format(self: FloatText, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (std.math.isNan(self.value)) {
            try writer.writeAll("nan");
            return;
        }
        var decimal_buf: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
        var scientific_buf: [std.fmt.float.bufferSize(.scientific, f64)]u8 = undefined;
        const decimal = std.fmt.float.render(&decimal_buf, self.value, .{ .mode = .decimal }) catch unreachable;
        const scientific = std.fmt.float.render(&scientific_buf, self.value, .{ .mode = .scientific }) catch unreachable;
        try writer.writeAll(if (scientific.len < decimal.len) scientific else decimal);
    }
};

/// A category word whose members the type table decides by each type's own
/// kind (`TypeTable.inCategory`).
pub const TypeCategory = enum {
    int,
    signed,
    unsigned,
    @"struct",
    @"enum",
    @"union",
    slice,
    array,
    pointer,
    vector,
    optional,
    @"error",
    closure,
};

// ── TypeInfo ────────────────────────────────────────────────────────────
// Resolved type information stored in the TypeTable.
// Unlike the AST-level `types.Type` which uses string names for references,
// TypeInfo uses TypeId handles, making it fully resolved and internable.

pub const TypeInfo = union(enum) {
    signed: u8, // bit width: 1–64
    unsigned: u8,
    f32,
    f64,
    void,
    bool,

    @"struct": StructInfo,
    @"enum": EnumInfo,
    @"union": UnionInfo,
    array: ArrayInfo,
    slice: SliceInfo,
    pointer: PointerInfo,
    many_pointer: ManyPointerInfo,
    vector: VectorInfo,
    function: FunctionInfo,
    closure: ClosureInfo,
    optional: OptionalInfo,
    failable: FailableInfo,
    pack: PackInfo,
    any,
    protocol: ProtocolInfo,
    @"error": ErrorSetInfo,
    noreturn,
    usize,
    isize,
    /// A comptime `Type` VALUE (see `TypeId.type_value`): an 8-byte type handle,
    /// distinct from the 16-byte boxed `any`.
    type_value,
    /// Resolution-failure sentinel (see `TypeId.unresolved`).
    unresolved,

    pub const StructInfo = struct {
        name: StringId,
        fields: []const Field,
        // True iff this struct backs a protocol value (registered via
        // `registerProtocolDecl`). Used by the optional code path: a
        // `?Protocol` is sentinel-shaped (the protocol struct itself,
        // null ctx == none) rather than the standard `{T, i1}` discriminated
        // layout — matching how `?Closure` works.
        is_protocol: bool = false,
        // Stable nominal identity, assigned once per decl pointer. Folds into
        // the intern key so two same-display-name authors get distinct TypeIds.
        // `0` == structural: the type is keyed by display name alone.
        nominal_id: u32 = 0,

        pub const Field = struct {
            name: StringId,
            ty: TypeId,
            visibility: ast.Visibility = .public,
        };
    };

    /// An enum: variants, each with a payload (`.void` when it carries none),
    /// and the tag's integer type. A payload-free enum's value IS its tag; a
    /// payload-carrying one is `{ tag, payload area }` sized by the widest
    /// payload, or its stated `layout` struct.
    pub const EnumInfo = struct {
        name: StringId,
        variants: []const Variant,
        tag_type: TypeId = .i64,
        /// The stated layout struct (`enum struct { … }`, an open set's shape).
        layout: ?TypeId = null,
        /// Explicit variant values (flags, custom values, explicit tags).
        values: ?[]const i64 = null,
        /// The `else NAME;` member: every value of the backing integer the named
        /// variants do not cover. Not a variant — layout, reflection and the
        /// member count see the named variants only.
        else_member: ?StringId = null,
        is_flags: bool = false,
        nominal_id: u32 = 0, // stable nominal identity; 0 == structural
        /// False only for a `declare(...)` forward placeholder not yet
        /// completed by `define`/`register_type`; `checkComptimeTypeResult`
        /// rejects it while accepting a legitimately empty `defined` enum.
        defined: bool = true,

        pub const Variant = struct {
            name: StringId,
            payload: TypeId = .void,
        };

        pub fn hasPayload(self: EnumInfo) bool {
            for (self.variants) |v| if (v.payload != .void) return true;
            return false;
        }
    };

    pub const UnionInfo = struct {
        name: StringId,
        fields: []const StructInfo.Field,
        nominal_id: u32 = 0, // stable nominal identity; 0 == structural
    };

    pub const ArrayInfo = struct {
        element: TypeId,
        /// The written N of `[N]T` / `[N:X]T` — what `.len` answers.
        length: u32,
        sentinel: ?i64 = null,

        /// Elements the value occupies: N, plus the terminator's slot.
        pub fn storageLen(self: ArrayInfo) u32 {
            return self.length + @intFromBool(self.sentinel != null);
        }
    };

    pub const SliceInfo = struct {
        element: TypeId,
        /// The integer type of the length word. `[]T` is `len_type == .i64`;
        /// any other `Len` is a distinct type with its own `{ptr, Len}` ABI.
        len_type: TypeId = .i64,
        /// The terminator of `[:X]T`: the element one past `.len`.
        sentinel: ?i64 = null,
    };

    pub const PointerInfo = struct {
        pointee: TypeId,
    };

    pub const ManyPointerInfo = struct {
        element: TypeId,
        sentinel: ?i64 = null,
    };

    pub const VectorInfo = struct {
        element: TypeId,
        length: u32,
    };

    pub const FunctionInfo = struct {
        params: []const TypeId,
        ret: TypeId,
        call_conv: CallConv = .default,
        /// Pack-variadic shape marker. When set, the signature represents a
        /// heterogeneous type pack: `params` is the fixed prefix, and a
        /// per-call-site type list binds the remainder. `pack_start == 0`
        /// with `params.len == 0` denotes `fn(..$args)`.
        pack_start: ?u32 = null,
        /// The signature ends in a `...` C-variadic tail: `params` is the
        /// fixed prefix and the C ABI carries the rest. Part of the type's
        /// identity — a fixed signature and the otherwise identical variadic one
        /// are different ABIs, and neither stands in for the other.
        is_c_variadic: bool = false,
    };

    pub const CallConv = enum {
        default,
        c,
        /// The Microsoft x64 convention on any x86-64 target.
        win64,

        /// The convention of a call of `fd`.
        pub fn ofDecl(fd: *const ast.FnDecl) CallConv {
            if (fd.abi == .win64) return .win64;
            return if (ast.takesCConvention(fd)) .c else .default;
        }

        /// A C convention: the call passes no implicit sx context, and each
        /// aggregate crosses as the convention places it.
        pub fn isC(self: CallConv) bool {
            return self != .default;
        }

        /// The `@abi(…)` of a function type of the convention, or the empty
        /// string for the sx convention.
        pub fn typeSuffix(self: CallConv) []const u8 {
            return switch (self) {
                .default => "",
                .c => " @abi(.c)",
                .win64 => " @abi(.win64)",
            };
        }
    };

    pub const ClosureInfo = struct {
        params: []const TypeId,
        ret: TypeId,
        /// Pack-variadic shape marker — same semantics as FunctionInfo.
        /// `Closure(..$args) -> $R` => params = [], pack_start = 0.
        pack_start: ?u32 = null,
        /// Non-null makes this an `@Init(T)` type (spec §5): a deferred
        /// construction recipe whose operations are `write(dest: *T)` — re-run
        /// on each call — and `site()`. Its representation IS the
        /// `{fnPtr, env}` closure pair — `params = [*T]`, `ret = void` — so
        /// layout, codegen, and the indirect-call path are shared verbatim; the
        /// marker keeps the type DISTINCT from an ordinary `Closure(*T)` (so
        /// neither converts to the other) and is what the operations key on.
        init_target: ?TypeId = null,
        /// Which `@Init(T)` this is. `0` is the FORMATION REQUEST a
        /// `$I/@Init(T)` parameter resolves to before an argument is formed
        /// against it — never the type of a value. A nonzero id indexes
        /// `Lowering.init_sites`: one per formation site, so two sites forming
        /// the same `T` are distinct types, each with its own `site()` and its
        /// own monomorphizations.
        init_site: u32 = 0,
        /// Non-null makes this the `@BuildBlock(P)` FORMATION REQUEST (spec §7):
        /// what a `$B/@BuildBlock(P)` parameter resolves to while its binder is
        /// unbound. No value has this type — the trailing block at such a
        /// parameter forms (or passes through) into a per-site implementor,
        /// which is a nominal struct rather than a closure
        /// (`TypeTable.buildBlockImplementorType`).
        build_protocol: ?TypeId = null,
    };

    pub const OptionalInfo = struct {
        child: TypeId,
    };

    /// Value-carrying failable `-> (T, !)` / `-> (A, B, !)`. `value` is the
    /// success type (`T`, or an anonymous product struct for ≥2 slots). `err`
    /// is the error-set. Not a product whose last field happens to be an
    /// error set — a distinct kind, illegal as a field/param/variable type.
    /// LLVM layout is flat `{ value-slots..., u32 tag }`.
    pub const FailableInfo = struct {
        value: TypeId,
        err: TypeId,
    };

    /// A heterogeneous variadic pack as a first-class type-system value: an
    /// ordered sequence of per-position element types. Comptime-only — a pack
    /// lowers to flat positional args before codegen and has NO runtime layout
    /// (sizeOf panics). `elements.len == 0` is a valid empty pack.
    pub const PackInfo = struct {
        elements: []const TypeId,
    };

    pub const ProtocolInfo = struct {
        name: StringId,
        methods: []const Method,

        pub const Method = struct {
            name: StringId,
            sig: TypeId, // function type
        };
    };

    /// An error channel. `tags` are qualified member ids from the TypeTable's
    /// `TagRegistry` (sorted, deduped) and ARE the set's identity; `name` is the
    /// spelling derived from them, and only a MEMBER-LESS channel (a bare `!`,
    /// an unresolved composition) is identified by that spelling instead.
    /// Runtime layout is `{ qualified_tag: u32, widest member payload }` — the
    /// tag is the channel's member id, and id 0 is "no error".
    pub const ErrorSetInfo = struct {
        name: StringId,
        tags: []const u32,
    };
};

// ── StringId ────────────────────────────────────────────────────────────

pub const StringId = enum(u32) {
    empty = 0,
    _,

    pub fn index(self: StringId) u32 {
        return @intFromEnum(self);
    }
};

// ── StringPool ──────────────────────────────────────────────────────────
// Intern strings for type/field/variant names. Deduplicates by content.

pub const StringPool = struct {
    /// Maps string content → StringId for dedup. Keys point to owned allocations in `strings`.
    map: std.StringHashMap(StringId),
    /// Owned string data indexed by StringId. Each entry is separately heap-allocated.
    strings: std.ArrayList([]const u8),
    next_id: u32,

    pub fn init(alloc: Allocator) StringPool {
        var pool = StringPool{
            .map = std.StringHashMap(StringId).init(alloc),
            .strings = std.ArrayList([]const u8).empty,
            .next_id = 1, // 0 is reserved for empty
        };
        // Slot 0 = empty string (not heap-allocated)
        pool.strings.append(alloc, "") catch unreachable;
        return pool;
    }

    pub fn deinit(self: *StringPool, alloc: Allocator) void {
        // Free heap-allocated strings (skip slot 0 which is a string literal)
        for (self.strings.items[1..]) |s| {
            alloc.free(@constCast(s));
        }
        self.strings.deinit(alloc);
        self.map.deinit();
    }

    pub fn intern(self: *StringPool, alloc: Allocator, str: []const u8) StringId {
        if (str.len == 0) return .empty;
        if (self.map.get(str)) |id| return id;

        const id: StringId = @enumFromInt(self.next_id);
        self.next_id += 1;

        // Allocate a stable copy — used as both map key and lookup value
        const owned = alloc.dupe(u8, str) catch unreachable;
        self.strings.append(alloc, owned) catch unreachable;
        self.map.put(owned, id) catch unreachable;

        return id;
    }

    pub fn get(self: *const StringPool, id: StringId) []const u8 {
        const idx = id.index();
        if (idx >= self.strings.items.len) return "";
        return self.strings.items[idx];
    }
};

// ── TagRegistry ─────────────────────────────────────────────────────────
// Error-member pool: (owning declaration, member name) → u32 id, monotonic,
// id 0 reserved for "no error". A member's identity is the PAIR, so
// `FooError.A` and `BooError.A` are two different members. Owner 0 is the
// anonymous owner — the member spelling written with no set in hand. A
// separate namespace from StringPool so ids stay dense (compact id→name table
// for `{}` interpolation + traces).

pub const TagRegistry = struct {
    /// The anonymous owner: a member named without a set to own it.
    pub const anonymous_owner: u32 = 0;

    const Key = struct { owner: u32, name: []const u8 };

    const KeyContext = struct {
        pub fn hash(_: KeyContext, k: Key) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(std.mem.asBytes(&k.owner));
            h.update(k.name);
            return h.final();
        }
        pub fn eql(_: KeyContext, a: Key, b: Key) bool {
            return a.owner == b.owner and std.mem.eql(u8, a.name, b.name);
        }
    };

    /// (owner, member name) → id. Key names point to owned allocations in `names`.
    map: std.HashMap(Key, u32, KeyContext, 80),
    /// id → member name. Index 0 is the reserved "" (no-error) slot.
    names: std.ArrayList([]const u8),
    /// id → owning set, parallel to `names`.
    owners: std.ArrayList(u32),
    /// id → the member's declared payload type, parallel to `names`. `.void` is
    /// a payload-free member.
    payloads: std.ArrayList(TypeId),
    /// owner → the owning declaration's spelling. Slot 0 is the anonymous owner.
    owner_names: std.ArrayList(StringId),
    /// owner → the error its declaration interns to, parallel to `owner_names`.
    owner_types: std.ArrayList(TypeId),
    /// owner → the source file that declared the owner, parallel to `owner_names`.
    owner_sources: std.ArrayList(StringId),
    /// owning declaration pointer → owner.
    owner_ids: std.AutoHashMap(*const anyopaque, u32),
    next_id: u32,

    pub fn init(alloc: Allocator) TagRegistry {
        var reg = TagRegistry{
            .map = std.HashMap(Key, u32, KeyContext, 80).init(alloc),
            .names = std.ArrayList([]const u8).empty,
            .owners = std.ArrayList(u32).empty,
            .payloads = std.ArrayList(TypeId).empty,
            .owner_names = std.ArrayList(StringId).empty,
            .owner_types = std.ArrayList(TypeId).empty,
            .owner_sources = std.ArrayList(StringId).empty,
            .owner_ids = std.AutoHashMap(*const anyopaque, u32).init(alloc),
            .next_id = 1, // 0 reserved for "no error"
        };
        reg.names.append(alloc, "") catch unreachable; // slot 0
        reg.owners.append(alloc, anonymous_owner) catch unreachable;
        reg.payloads.append(alloc, .void) catch unreachable;
        reg.owner_names.append(alloc, .empty) catch unreachable; // anonymous owner
        reg.owner_types.append(alloc, .void) catch unreachable;
        reg.owner_sources.append(alloc, .empty) catch unreachable;
        return reg;
    }

    pub fn deinit(self: *TagRegistry, alloc: Allocator) void {
        for (self.names.items[1..]) |n| alloc.free(@constCast(n));
        self.names.deinit(alloc);
        self.owners.deinit(alloc);
        self.payloads.deinit(alloc);
        self.owner_names.deinit(alloc);
        self.owner_types.deinit(alloc);
        self.owner_sources.deinit(alloc);
        self.owner_ids.deinit();
        self.map.deinit();
    }

    /// The owner id of the declaration at `decl`, allocating one on first sight.
    /// `name` is its spelling, which a set of its members renders as.
    pub fn internOwner(self: *TagRegistry, alloc: Allocator, decl: *const anyopaque, name: StringId) u32 {
        const gop = self.owner_ids.getOrPut(decl) catch unreachable;
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(self.owner_names.items.len);
            self.owner_names.append(alloc, name) catch unreachable;
            self.owner_types.append(alloc, .void) catch unreachable;
            self.owner_sources.append(alloc, .empty) catch unreachable;
        }
        self.owner_names.items[gop.value_ptr.*] = name;
        return gop.value_ptr.*;
    }

    pub fn intern(self: *TagRegistry, alloc: Allocator, owner: u32, name: []const u8) u32 {
        if (self.map.get(.{ .owner = owner, .name = name })) |id| return id;
        const id = self.next_id;
        self.next_id += 1;
        const owned = alloc.dupe(u8, name) catch unreachable;
        self.names.append(alloc, owned) catch unreachable;
        self.owners.append(alloc, owner) catch unreachable;
        self.payloads.append(alloc, .void) catch unreachable;
        self.map.put(.{ .owner = owner, .name = owned }, id) catch unreachable;
        return id;
    }

    pub fn getName(self: *const TagRegistry, id: u32) []const u8 {
        if (id >= self.names.items.len) return "";
        return self.names.items[id];
    }

    pub fn setPayload(self: *TagRegistry, id: u32, ty: TypeId) void {
        self.payloads.items[id] = ty;
    }

    pub fn payloadOf(self: *const TagRegistry, id: u32) TypeId {
        if (id >= self.payloads.items.len) return .void;
        return self.payloads.items[id];
    }

    pub fn ownerOf(self: *const TagRegistry, id: u32) u32 {
        if (id >= self.owners.items.len) return anonymous_owner;
        return self.owners.items[id];
    }

    pub fn ownerName(self: *const TagRegistry, owner: u32) StringId {
        if (owner >= self.owner_names.items.len) return .empty;
        return self.owner_names.items[owner];
    }

    pub fn setOwnerType(self: *TagRegistry, owner: u32, ty: TypeId) void {
        if (owner >= self.owner_types.items.len) return;
        self.owner_types.items[owner] = ty;
    }

    pub fn ownerType(self: *const TagRegistry, owner: u32) TypeId {
        if (owner >= self.owner_types.items.len) return .void;
        return self.owner_types.items[owner];
    }

    pub fn setOwnerSource(self: *TagRegistry, owner: u32, source: StringId) void {
        if (owner >= self.owner_sources.items.len) return;
        self.owner_sources.items[owner] = source;
    }

    pub fn ownerSource(self: *const TagRegistry, owner: u32) StringId {
        if (owner >= self.owner_sources.items.len) return .empty;
        return self.owner_sources.items[owner];
    }
};

// ── TypeTable ───────────────────────────────────────────────────────────
// Holds all resolved types. Builtins in slots 0–15, user types interned from 16+.

pub const TypeTable = struct {
    infos: std.ArrayList(TypeInfo),
    strings: StringPool,
    /// Global error-tag pool (string → u32 id). Populated as `error { ... }`
    /// sets are registered; queried when lowering `error.X` value expressions.
    tags: TagRegistry,
    /// Maps TypeInfo → TypeId for dedup of structural types
    intern_map: std.HashMap(TypeKey, TypeId, TypeKeyContext, 80),
    /// Stable nominal identity: the declaring decl's pointer → its TypeId. The
    /// `fn_decl_fids` analogue — one entry per declaring decl, so two
    /// same-display-name declarations resolve to distinct TypeIds via their own
    /// decl pointer. Keyed by the opaque `RawDeclRef` inner pointer (e.g.
    /// `*const ast.StructDecl`) — the SAME pointer the import raw-facts hold and
    /// `registerStructDecl` receives, so registration and resolution agree on
    /// identity without threading the wrapping `ast.Node`. Populated by the
    /// resolver as it assigns nominal ids.
    type_decl_tids: std.AutoHashMap(*const anyopaque, TypeId),
    /// Every slot a `meta.define` has filled.
    meta_defined: std.AutoHashMap(TypeId, void),
    /// Every empty struct a reference interned for a name no type had
    /// registered yet: the slot that name's declaration or `meta.define` fills.
    forward_stubs: std.AutoHashMap(TypeId, void),
    /// Anonymous construction shapes retain each field's construction handle.
    anon_struct_map: std.StringHashMap(TypeId),
    anon_defaults_map: std.StringHashMap(TypeId),
    instance_shapes: std.StringHashMap(TypeId),
    /// Construction handles retain annotation defaults; equality uses this shape handle.
    canonical_types: std.AutoHashMap(TypeId, TypeId),
    /// Name → the lowest-index struct, union, enum or error type holding it.
    name_index: std.AutoHashMap(StringId, TypeId),
    alloc: Allocator,
    /// Owns the element/param slices duped by the type constructors
    /// (`functionType*`, `closureType*`, `packType`). Freed wholesale in
    /// `deinit` — these slices live as long as the table, so an arena avoids
    /// per-slice bookkeeping and the owned-vs-borrowed ambiguity that blocks
    /// freeing them individually.
    slice_arena: std.heap.ArenaAllocator,
    /// Target pointer size in bytes (4 for wasm32, 8 for 64-bit targets).
    pointer_size: u8 = 8,
    /// Interned StringId of `@VaList`, once interned.
    va_list_name: ?StringId = null,
    /// Incremented whenever an existing TypeInfo entry is replaced in place.
    layout_revision: u64 = 0,
    /// Memoized C-variadic cursor reach per TypeId (direct and crossed states).
    cursor_reach: std.ArrayList(CursorReachEntry) = .empty,
    /// Per-walk generation markers for `(TypeId, crossed)` during reachability walks.
    cursor_seen: std.ArrayList(u32) = .empty,
    cursor_gen: u32 = 0,

    pub fn init(alloc: Allocator) TypeTable {
        var table = TypeTable{
            .infos = std.ArrayList(TypeInfo).empty,
            .strings = StringPool.init(alloc),
            .tags = TagRegistry.init(alloc),
            .intern_map = std.HashMap(TypeKey, TypeId, TypeKeyContext, 80).init(alloc),
            .type_decl_tids = std.AutoHashMap(*const anyopaque, TypeId).init(alloc),
            .meta_defined = std.AutoHashMap(TypeId, void).init(alloc),
            .forward_stubs = std.AutoHashMap(TypeId, void).init(alloc),
            .anon_struct_map = std.StringHashMap(TypeId).init(alloc),
            .anon_defaults_map = std.StringHashMap(TypeId).init(alloc),
            .instance_shapes = std.StringHashMap(TypeId).init(alloc),
            .canonical_types = std.AutoHashMap(TypeId, TypeId).init(alloc),
            .name_index = std.AutoHashMap(StringId, TypeId).init(alloc),
            .alloc = alloc,
            .slice_arena = std.heap.ArenaAllocator.init(alloc),
        };

        // Pre-populate builtin slots 0–17 (must match TypeId enum order)
        const builtins = [_]TypeInfo{
            .unresolved, // 0: resolution-failure sentinel
            .bool, // 1
            .{ .signed = 8 }, // 2: i8
            .{ .signed = 16 }, // 3: i16
            .{ .signed = 32 }, // 4: i32
            .{ .signed = 64 }, // 5: i64
            .{ .unsigned = 8 }, // 6: u8
            .{ .unsigned = 16 }, // 7: u16
            .{ .unsigned = 32 }, // 8: u32
            .{ .unsigned = 64 }, // 9: u64
            .f32, // 10
            .f64, // 11
            .{ .slice = .{ .element = .u8, .len_type = .i64 } }, // 12: string
            .any, // 13
            .noreturn, // 14
            .isize, // 15: isize (pointer-sized signed)
            .usize, // 16: usize (pointer-sized unsigned)
            .void, // 17
            .{ .slice = .{ .element = .u8, .len_type = .i64, .sentinel = 0 } }, // 18: [:0]u8
            .type_value, // 19: comptime `Type` value (8-byte handle, distinct from any)
        };
        // Seed intern_map so `intern(.{ .signed = 8 })` answers `.i8`.
        for (&builtins, 0..) |info, i| {
            table.infos.append(alloc, info) catch unreachable;
            table.intern_map.putNoClobber(.{ .info = info }, TypeId.fromIndex(@intCast(i))) catch unreachable;
        }
        // Pad the reserved builtin headroom (slots after the real builtins, up to
        // `first_user`) with the `unresolved` tripwire: these slots are never a
        // legitimate type, so any reference panics in `sizeOf`/`get` rather than
        // silently aliasing a user type. Reserving the range keeps user TypeIds
        // stable as new builtins are added (no snapshot churn).
        std.debug.assert(table.infos.items.len <= TypeId.first_user);
        while (table.infos.items.len < TypeId.first_user) {
            table.infos.append(alloc, .unresolved) catch unreachable;
        }

        return table;
    }

    pub fn deinit(self: *TypeTable) void {
        self.infos.deinit(self.alloc);
        self.strings.deinit(self.alloc);
        self.tags.deinit(self.alloc);
        self.intern_map.deinit();
        self.type_decl_tids.deinit();
        self.meta_defined.deinit();
        self.forward_stubs.deinit();
        self.anon_struct_map.deinit();
        self.anon_defaults_map.deinit();
        self.instance_shapes.deinit();
        self.canonical_types.deinit();
        self.name_index.deinit();
        self.cursor_reach.deinit(self.alloc);
        self.cursor_seen.deinit(self.alloc);
        self.slice_arena.deinit();
    }

    /// Look up the TypeInfo for a given TypeId.
    pub fn get(self: *const TypeTable, id: TypeId) TypeInfo {
        return self.infos.items[id.index()];
    }

    fn appendInfo(self: *TypeTable, info: TypeInfo) TypeId {
        const id = TypeId.fromIndex(@intCast(self.infos.items.len));
        self.infos.append(self.alloc, info) catch unreachable;
        if (indexedName(info)) |name| {
            const gop = self.name_index.getOrPut(name) catch unreachable;
            if (!gop.found_existing) gop.value_ptr.* = id;
        }
        return id;
    }

    /// Intern a TypeInfo, returning the existing TypeId if structurally equal.
    pub fn intern(self: *TypeTable, info: TypeInfo) TypeId {
        const key = TypeKey{ .info = info };
        if (self.intern_map.get(key)) |existing| {
            return existing;
        }
        const id = self.appendInfo(info);
        self.intern_map.putNoClobber(key, id) catch unreachable;
        self.recordCanonicalType(id, info, false);
        return id;
    }

    pub fn canonicalType(self: *const TypeTable, id: TypeId) TypeId {
        if (id.isBuiltin()) return id;
        return self.canonical_types.get(id) orelse id;
    }

    pub fn sameType(self: *const TypeTable, a: TypeId, b: TypeId) bool {
        return self.canonicalType(a) == self.canonicalType(b);
    }

    pub fn sameTypes(self: *const TypeTable, a: []const TypeId, b: []const TypeId) bool {
        if (a.len != b.len) return false;
        for (a, b) |left, right| if (!self.sameType(left, right)) return false;
        return true;
    }

    pub fn recordInstanceShape(self: *TypeTable, id: TypeId, key: []const u8) void {
        if (self.instance_shapes.get(key)) |canonical| {
            if (id != canonical) self.canonical_types.put(id, canonical) catch unreachable;
        } else {
            const owned = self.slice_arena.allocator().dupe(u8, key) catch unreachable;
            self.instance_shapes.put(owned, id) catch unreachable;
        }
    }

    fn canonicalSlice(self: *TypeTable, comptime T: type, values: []const T, comptime field: ?[]const u8) []const T {
        for (values) |value| {
            const ty = if (field) |f| @field(value, f) else value;
            if (ty != self.canonicalType(ty)) break;
        } else return values;
        const result = self.slice_arena.allocator().dupe(T, values) catch unreachable;
        for (result) |*value| {
            if (field) |f| {
                @field(value, f) = self.canonicalType(@field(value, f));
            } else {
                value.* = self.canonicalType(value.*);
            }
        }
        return result;
    }

    fn recordCanonicalType(self: *TypeTable, id: TypeId, info: TypeInfo, anonymous: bool) void {
        var shape = info;
        switch (shape) {
            .pointer => |*p| p.pointee = self.canonicalType(p.pointee),
            .many_pointer => |*p| p.element = self.canonicalType(p.element),
            .slice => |*s| s.element = self.canonicalType(s.element),
            .array => |*a| a.element = self.canonicalType(a.element),
            .vector => |*v| v.element = self.canonicalType(v.element),
            .optional => |*o| o.child = self.canonicalType(o.child),
            .failable => |*f| f.value = self.canonicalType(f.value),
            .pack => |*p| p.elements = self.canonicalSlice(TypeId, p.elements, null),
            .function => |*f| {
                f.params = self.canonicalSlice(TypeId, f.params, null);
                f.ret = self.canonicalType(f.ret);
            },
            .closure => |*c| {
                c.params = self.canonicalSlice(TypeId, c.params, null);
                c.ret = self.canonicalType(c.ret);
                if (c.init_target) |t| c.init_target = self.canonicalType(t);
            },
            .@"struct" => |*s| {
                if (!anonymous) return;
                s.fields = self.canonicalSlice(TypeInfo.StructInfo.Field, s.fields, "ty");
                if (s.fields.ptr == info.@"struct".fields.ptr) return;
            },
            .@"union" => |*u| {
                if (!anonymous) return;
                u.fields = self.canonicalSlice(TypeInfo.StructInfo.Field, u.fields, "ty");
                if (u.fields.ptr == info.@"union".fields.ptr) return;
            },
            .@"enum" => |*e| {
                if (!anonymous) return;
                e.variants = self.canonicalSlice(TypeInfo.EnumInfo.Variant, e.variants, "payload");
                if (e.layout) |t| e.layout = self.canonicalType(t);
                if (e.variants.ptr == info.@"enum".variants.ptr and e.layout == info.@"enum".layout) return;
            },
            else => return,
        }
        if (!anonymous and typeInfoEql(info, shape)) return;
        const canonical = if (anonymous) self.internAnonShape(shape) else self.intern(shape);
        self.canonical_types.put(id, canonical) catch unreachable;
    }

    /// Intern an anonymous struct or enum keyed by its shape and the defaults
    /// its fields or payloads write: two written the same way but for their
    /// defaults are two types, the same type under `sameType`.
    pub fn internAnonDefaults(self: *TypeTable, info: TypeInfo, defaults: []const ?*const ast.Node) TypeId {
        const shape = self.internAnonShape(info);
        for (defaults) |value| {
            if (value != null) break;
        } else return shape;
        const slot = self.anonDefaultsSlot(shape, defaults);
        if (slot.found_existing) return slot.value_ptr.*;
        const id = self.appendInfo(info);
        slot.value_ptr.* = id;
        self.canonical_types.put(id, self.canonicalType(shape)) catch unreachable;
        return id;
    }

    /// Intern an anonymous struct holding a field that has no type yet, keyed
    /// by the defaults its fields write. It has no shape until
    /// `shapeUntypedAnon` gives it its typed fields.
    pub fn internUntypedAnon(self: *TypeTable, info: TypeInfo, defaults: []const ?*const ast.Node) TypeId {
        const slot = self.anonDefaultsSlot(null, defaults);
        if (!slot.found_existing) slot.value_ptr.* = self.appendInfo(info);
        return slot.value_ptr.*;
    }

    /// Give `id`, interned by `internUntypedAnon`, the shape of its typed
    /// `fields`: the struct written with these fields and `defaults` is `id`.
    /// Field storage must outlive the table.
    pub fn shapeUntypedAnon(self: *TypeTable, id: TypeId, fields: []const TypeInfo.StructInfo.Field, defaults: []const ?*const ast.Node) void {
        const shape = self.internAnonStruct(fields);
        const slot = self.anonDefaultsSlot(shape, defaults);
        if (!slot.found_existing) slot.value_ptr.* = id;
        self.canonical_types.put(id, self.canonicalType(shape)) catch unreachable;
    }

    const AnonDefaultsSlot = std.StringHashMap(TypeId).GetOrPutResult;

    /// The `anon_defaults_map` slot of the anonymous type of `shape` whose
    /// fields or payloads write `defaults`; of the one that has no shape yet
    /// when `shape` is null.
    fn anonDefaultsSlot(self: *TypeTable, shape: ?TypeId, defaults: []const ?*const ast.Node) AnonDefaultsSlot {
        var key = std.ArrayList(u8).empty;
        defer key.deinit(self.alloc);
        if (shape) |id| key.appendSlice(self.alloc, std.mem.asBytes(&id)) catch unreachable;
        for (defaults) |value| {
            key.appendSlice(self.alloc, std.mem.asBytes(&value)) catch unreachable;
        }
        const slot = self.anon_defaults_map.getOrPut(key.items) catch unreachable;
        if (!slot.found_existing) slot.key_ptr.* = self.slice_arena.allocator().dupe(u8, key.items) catch unreachable;
        return slot;
    }

    /// Intern a default-free anonymous struct. Field storage must outlive the table.
    pub fn internAnonStruct(self: *TypeTable, fields: []const TypeInfo.StructInfo.Field) TypeId {
        return self.internAnonShape(.{ .@"struct" = .{
            .name = self.internString("__anon"),
            .fields = fields,
        } });
    }

    /// Anonymous positional (or named) product — the type of `.{a, b}` and of
    /// a multi-return `-> (A, B)`. Field names are `names[i]` when present and
    /// non-empty, else `"0"`, `"1"`, … Shape-interned.
    pub fn internProduct(self: *TypeTable, field_tys: []const TypeId, names: ?[]const StringId) TypeId {
        const fields = self.alloc.alloc(TypeInfo.StructInfo.Field, field_tys.len) catch unreachable;
        for (field_tys, 0..) |ty, i| {
            const name = blk: {
                if (names) |ns| {
                    if (i < ns.len) {
                        const s = self.getString(ns[i]);
                        if (s.len > 0 and !std.mem.eql(u8, s, "!")) break :blk ns[i];
                    }
                }
                var buf: [16]u8 = undefined;
                break :blk self.internString(std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable);
            };
            fields[i] = .{ .name = name, .ty = ty };
        }
        return self.internAnonStruct(fields);
    }

    /// The failable `(value, !err)`. A `void` value is no slot, so
    /// `(void, !E)` is the pure failable `!E`: the error set itself.
    pub fn internFailable(self: *TypeTable, value: TypeId, err: TypeId) TypeId {
        if (value == .void) return err;
        return self.intern(.{ .failable = .{ .value = value, .err = err } });
    }

    /// Anonymous product: `internProduct` / untyped `.{ … }`. Display name `__anon`.
    pub fn isAnonStruct(self: *const TypeTable, id: TypeId) bool {
        if (id.isBuiltin()) return false;
        const info = self.get(id);
        if (info != .@"struct") return false;
        return std.mem.eql(u8, self.getString(info.@"struct".name), "__anon");
    }

    pub fn productLen(self: *const TypeTable, id: TypeId) ?usize {
        if (!self.isAnonStruct(id)) return null;
        return self.get(id).@"struct".fields.len;
    }

    pub fn productFieldType(self: *const TypeTable, id: TypeId, i: usize) TypeId {
        return self.get(id).@"struct".fields[i].ty;
    }

    pub fn productFieldName(self: *const TypeTable, id: TypeId, i: usize) ?StringId {
        if (!self.isAnonStruct(id)) return null;
        const s = self.get(id).@"struct";
        return if (i < s.fields.len) s.fields[i].name else null;
    }

    /// Product of `field_ids`, or a failable when the last field is an error set.
    pub fn internFieldsAsProductOrFailable(self: *TypeTable, field_ids: []const TypeId, names: ?[]const StringId) TypeId {
        const n = field_ids.len;
        if (n > 0 and !field_ids[n - 1].isBuiltin() and self.get(field_ids[n - 1]) == .@"error") {
            return self.internFailableFields(field_ids[0 .. n - 1], field_ids[n - 1], if (names) |ns| ns[0 .. n - 1] else null);
        }
        return self.internProduct(field_ids, names);
    }

    /// The failable over the value fields `values` and the channel `err`: no
    /// value field is the pure failable, one is that value, more are a product.
    pub fn internFailableFields(self: *TypeTable, values: []const TypeId, err: TypeId, names: ?[]const StringId) TypeId {
        const value: TypeId = switch (values.len) {
            0 => .void,
            1 => values[0],
            else => self.internProduct(values, names),
        };
        return self.internFailable(value, err);
    }

    /// Value slots of a failable: an anonymous product (`-> (A, B, !)`)
    /// flattens to its fields; a named struct or any other success type is
    /// one slot.
    pub fn failableValueSlotCount(self: *const TypeTable, f: TypeInfo.FailableInfo) usize {
        if (self.isAnonStruct(f.value)) return self.get(f.value).@"struct".fields.len;
        return 1;
    }

    pub fn failableValueSlotType(self: *const TypeTable, f: TypeInfo.FailableInfo, i: usize) TypeId {
        if (self.isAnonStruct(f.value)) return self.get(f.value).@"struct".fields[i].ty;
        std.debug.assert(i == 0);
        return f.value;
    }

    /// Flat ABI field types of a failable: value slots then the error set.
    pub fn failableAbiTypes(self: *const TypeTable, f: TypeInfo.FailableInfo, alloc: Allocator) []TypeId {
        const n = self.failableValueSlotCount(f);
        const out = alloc.alloc(TypeId, n + 1) catch unreachable;
        for (0..n) |i| out[i] = self.failableValueSlotType(f, i);
        out[n] = f.err;
        return out;
    }

    /// Byte offset of the error slot inside a failable value.
    pub fn failableErrorOffset(self: *const TypeTable, f: TypeInfo.FailableInfo) usize {
        var off: usize = 0;
        const n = self.failableValueSlotCount(f);
        for (0..n) |i| {
            const fty = self.failableValueSlotType(f, i);
            off = std.mem.alignForward(usize, off, self.typeAlignBytes(fty));
            off += self.typeSizeBytes(fty);
        }
        return std.mem.alignForward(usize, off, self.typeAlignBytes(f.err));
    }

    /// Intern an anonymous shape by its ordered members, retaining nested
    /// construction handles. `sameType` compares their canonical shapes.
    /// Slices inside `info` must outlive the table.
    pub fn internAnonShape(self: *TypeTable, info: TypeInfo) TypeId {
        var key = std.ArrayList(u8).empty;
        defer key.deinit(self.alloc);
        key.append(self.alloc, @intFromEnum(std.meta.activeTag(info))) catch unreachable;
        // Optional components get a presence byte so "absent" can never
        // alias a value's raw bytes.
        switch (info) {
            .@"struct" => |s| {
                for (s.fields) |f| {
                    key.appendSlice(self.alloc, std.mem.asBytes(&f.name)) catch unreachable;
                    key.appendSlice(self.alloc, std.mem.asBytes(&f.ty)) catch unreachable;
                }
            },
            .@"union" => |u| {
                for (u.fields) |f| {
                    key.appendSlice(self.alloc, std.mem.asBytes(&f.name)) catch unreachable;
                    key.appendSlice(self.alloc, std.mem.asBytes(&f.ty)) catch unreachable;
                }
            },
            .@"enum" => |e| {
                for (e.variants) |v| {
                    key.appendSlice(self.alloc, std.mem.asBytes(&v.name)) catch unreachable;
                    key.appendSlice(self.alloc, std.mem.asBytes(&v.payload)) catch unreachable;
                }
                key.append(self.alloc, if (e.is_flags) 1 else 0) catch unreachable;
                key.appendSlice(self.alloc, std.mem.asBytes(&e.tag_type)) catch unreachable;
                key.append(self.alloc, if (e.layout != null) 1 else 0) catch unreachable;
                if (e.layout) |lt| key.appendSlice(self.alloc, std.mem.asBytes(&lt)) catch unreachable;
                key.append(self.alloc, if (e.values != null) 1 else 0) catch unreachable;
                if (e.values) |vals| for (vals) |v| {
                    key.appendSlice(self.alloc, std.mem.asBytes(&v)) catch unreachable;
                };
                key.append(self.alloc, if (e.else_member != null) 1 else 0) catch unreachable;
                if (e.else_member) |m| key.appendSlice(self.alloc, std.mem.asBytes(&m)) catch unreachable;
            },
            // Only anonymous nominal shapes route here; a non-nominal info
            // is a caller bug.
            else => unreachable,
        }
        if (self.anon_struct_map.get(key.items)) |existing| return existing;
        const id = self.appendInfo(info);
        const owned_key = self.slice_arena.allocator().dupe(u8, key.items) catch unreachable;
        self.anon_struct_map.put(owned_key, id) catch unreachable;
        self.recordCanonicalType(id, info, true);
        return id;
    }

    /// Intern a nominal type (struct/enum/union) under a
    /// stable nominal identity. `nominal_id` folds into the intern key so two
    /// authors that share a display name still get distinct TypeIds. With
    /// `nominal_id == 0` this is byte-identical to `intern` (structural keying),
    /// which is the only id used until same-name shadows land. Passing a nonzero
    /// id for a non-nominal info is a caller bug (the id would be dropped).
    pub fn internNominal(self: *TypeTable, info: TypeInfo, nominal_id: u32) TypeId {
        var stamped = info;
        switch (stamped) {
            .@"struct" => |*s| s.nominal_id = nominal_id,
            .@"enum" => |*e| e.nominal_id = nominal_id,
            .@"union" => |*u| u.nominal_id = nominal_id,
            else => std.debug.assert(nominal_id == 0),
        }
        return self.intern(stamped);
    }

    /// Replace the TypeInfo for an existing TypeId WITHOUT changing its intern
    /// key. Used when a forward-declared type (struct with empty fields) gets
    /// its full definition later: the key is the display name + nominal id, and
    /// a field-fill touches neither. Asserts the key is unchanged so a real
    /// re-key can't sneak through this path (use `replaceKeyedInfo` for that).
    pub fn updatePreservingKey(self: *TypeTable, id: TypeId, info: TypeInfo) void {
        const idx = id.index();
        const old = self.infos.items[idx];
        std.debug.assert((TypeKeyContext{}).eql(.{ .info = old }, .{ .info = info }));
        std.debug.assert(std.meta.eql(indexedName(old), indexedName(info)));
        self.infos.items[idx] = info;
        self.layout_revision += 1;
        self.cursor_reach.clearRetainingCapacity();
    }

    /// Replace the TypeInfo for an existing TypeId AND re-key `intern_map` to
    /// match the new info. The one legitimate re-key is the anonymous-type
    /// rename (`__anon` → `Parent.field`), which mutates the display name and
    /// therefore the key. Removes the stale key and installs the new one so the
    /// renamed type interns and looks up under its new name only.
    pub fn replaceKeyedInfo(self: *TypeTable, id: TypeId, info: TypeInfo) void {
        const idx = id.index();
        const old = self.infos.items[idx];
        _ = self.intern_map.remove(.{ .info = old });
        self.infos.items[idx] = info;
        self.layout_revision += 1;
        self.cursor_reach.clearRetainingCapacity();
        self.intern_map.put(.{ .info = info }, id) catch unreachable;
        const old_name = indexedName(old);
        const new_name = indexedName(info);
        if (std.meta.eql(old_name, new_name)) return;
        if (old_name) |name| {
            const lowest = self.name_index.getPtr(name).?;
            if (lowest.* == id) {
                for (self.infos.items[idx + 1 ..], idx + 1..) |later, i| {
                    if (indexedName(later) == name) {
                        lowest.* = TypeId.fromIndex(@intCast(i));
                        break;
                    }
                } else _ = self.name_index.remove(name);
            }
        }
        if (new_name) |name| {
            const gop = self.name_index.getOrPut(name) catch unreachable;
            if (!gop.found_existing or gop.value_ptr.index() > idx) gop.value_ptr.* = id;
        }
    }

    /// The prelude's `TypeInfo` — the shape `@typeInfo` reflects a type into.
    /// `.unresolved` only where the prelude is absent.
    pub fn typeInfoType(self: *TypeTable) TypeId {
        return self.findByName(self.internString("TypeInfo")) orelse .unresolved;
    }

    /// The lowest-index struct, union, enum or error type named `name`.
    pub fn findByName(self: *const TypeTable, name: StringId) ?TypeId {
        return self.name_index.get(name);
    }

    /// The type interned under the key of `info`. Interns nothing.
    pub fn findInterned(self: *const TypeTable, info: TypeInfo) ?TypeId {
        return self.intern_map.get(.{ .info = info });
    }

    /// The empty struct a reference to `name` resolves to while no type of
    /// that name has registered.
    pub fn forwardStub(self: *TypeTable, name: StringId) TypeId {
        const id = self.intern(.{ .@"struct" = .{ .name = name, .fields = &.{} } });
        self.forward_stubs.put(id, {}) catch unreachable;
        return id;
    }

    /// True when `id` is some declaration's registered slot — as opposed to a
    /// forward-reference stub, which no declaration has claimed yet.
    pub fn isDeclSlot(self: *const TypeTable, id: TypeId) bool {
        var it = self.type_decl_tids.valueIterator();
        while (it.next()) |claimed| {
            if (claimed.* == id) return true;
        }
        return false;
    }

    /// True when `ty` IS the C-variadic cursor. Its storage is the target's
    /// `va_list`, substituted when the declaration registers, so identity is
    /// the whole test — the layout says nothing about the type.
    pub fn isCVariadicCursor(self: *const TypeTable, ty: TypeId) bool {
        if (ty.isBuiltin()) return false;
        const va_name = self.va_list_name orelse return false;
        const info = self.get(ty);
        if (info != .@"struct") return false;
        return info.@"struct".name == va_name;
    }

    /// True when `ty` is `*@VaList` — the borrow an sx helper reads through.
    pub fn isCVariadicCursorPointer(self: *const TypeTable, ty: TypeId) bool {
        if (ty.isBuiltin()) return false;
        return switch (self.get(ty)) {
            .pointer => |p| self.isCVariadicCursor(p.pointee),
            else => false,
        };
    }

    /// How a type reaches C-variadic cursor storage.
    pub const CursorReach = enum {
        none,
        /// The type's own bytes ARE cursor storage, or contain some.
        owned,
        /// The type addresses cursor storage another frame holds.
        borrowed,
    };

    const CursorReachEntry = packed struct(u8) {
        direct: u2 = 0,
        crossed: u2 = 0,
        _pad: u4 = 0,

        fn get(self: CursorReachEntry, crossed: bool) ?CursorReach {
            const bits: u2 = if (crossed) self.crossed else self.direct;
            return switch (bits) {
                0 => null,
                1 => .none,
                2 => .owned,
                3 => .borrowed,
            };
        }

        fn set(self: *CursorReachEntry, crossed: bool, reach: CursorReach) void {
            const bits: u2 = switch (reach) {
                .none => 1,
                .owned => 2,
                .borrowed => 3,
            };
            if (crossed) self.crossed = bits else self.direct = bits;
        }
    };

    /// How `ty` reaches a `@VaList`. The cursor's rules govern every type that
    /// carries one, not the two bare spellings alone: `[1]@VaList` is cursor
    /// storage the same way `@VaList` is, and a struct of `*@VaList` dangles the
    /// same way the borrow does.
    pub fn cvariadicCursorReach(self: *TypeTable, ty: TypeId) CursorReach {
        if (ty.isBuiltin() or self.va_list_name == null) return .none;
        const idx = ty.index();
        if (idx < self.cursor_reach.items.len) {
            if (self.cursor_reach.items[idx].get(false)) |cached| return cached;
        }
        const needed = self.infos.items.len;
        if (self.cursor_reach.items.len < needed) {
            const old_len = self.cursor_reach.items.len;
            self.cursor_reach.resize(self.alloc, needed) catch unreachable;
            @memset(self.cursor_reach.items[old_len..], .{});
        }
        if (self.cursor_seen.items.len < needed * 2) {
            const old_len = self.cursor_seen.items.len;
            self.cursor_seen.resize(self.alloc, needed * 2) catch unreachable;
            @memset(self.cursor_seen.items[old_len..], 0);
        }
        self.cursor_gen +%= 1;
        if (self.cursor_gen == 0) {
            @memset(self.cursor_seen.items, 0);
            self.cursor_gen = 1;
        }
        var hit_seen = false;
        const reach = self.cursorReachOf(ty, false, &hit_seen);
        self.cursor_reach.items[idx].set(false, reach);
        return reach;
    }

    /// The reach of `ty` read `crossed` indirections deep. Every by-value edge
    /// carries that state along and every pointer, many-pointer, and slice edge
    /// sets it, so a cursor found before the first indirection is storage the
    /// value holds and one found after it is storage the value addresses. A
    /// function type is a code address: its parameters are the callee's storage,
    /// not the value's.
    fn cursorReachOf(self: *TypeTable, ty: TypeId, crossed: bool, hit_seen: *bool) CursorReach {
        if (ty.isBuiltin()) return .none;
        const idx = ty.index();
        if (self.cursor_reach.items[idx].get(crossed)) |cached| return cached;
        const seen_slot = idx * 2 + @as(usize, @intFromBool(crossed));
        if (self.cursor_seen.items[seen_slot] == self.cursor_gen) {
            hit_seen.* = true;
            return .none;
        }
        if (self.isCVariadicCursor(ty)) {
            const reach: CursorReach = if (crossed) .borrowed else .owned;
            self.cursor_reach.items[idx].set(crossed, reach);
            return reach;
        }
        self.cursor_seen.items[seen_slot] = self.cursor_gen;
        var sub_hit = false;
        const best: CursorReach = if (crossed) .borrowed else .owned;
        const reach: CursorReach = switch (self.get(ty)) {
            .@"struct" => |s| self.fieldsCursorReach(s.fields, crossed, &sub_hit),
            .@"union" => |u| self.fieldsCursorReach(u.fields, crossed, &sub_hit),
            .@"enum" => |e| blk: {
                var found: CursorReach = .none;
                for (e.variants) |v| {
                    found = strongerReach(found, self.cursorReachOf(v.payload, crossed, &sub_hit));
                    if (found == best) break;
                }
                break :blk found;
            },
            .failable => |f| blk: {
                const v = self.cursorReachOf(f.value, crossed, &sub_hit);
                if (v == best) break :blk v;
                break :blk strongerReach(v, self.cursorReachOf(f.err, crossed, &sub_hit));
            },
            .array => |a| self.cursorReachOf(a.element, crossed, &sub_hit),
            .vector => |v| self.cursorReachOf(v.element, crossed, &sub_hit),
            .optional => |o| self.cursorReachOf(o.child, crossed, &sub_hit),
            .pointer => |p| self.cursorReachOf(p.pointee, true, &sub_hit),
            .many_pointer => |p| self.cursorReachOf(p.element, true, &sub_hit),
            .slice => |s| self.cursorReachOf(s.element, true, &sub_hit),
            else => .none,
        };
        if (!sub_hit or reach == best) {
            self.cursor_reach.items[idx].set(crossed, reach);
        } else {
            hit_seen.* = true;
        }
        return reach;
    }

    fn fieldsCursorReach(self: *TypeTable, fields: []const TypeInfo.StructInfo.Field, crossed: bool, hit_seen: *bool) CursorReach {
        var found: CursorReach = .none;
        const best: CursorReach = if (crossed) .borrowed else .owned;
        for (fields) |f| {
            found = strongerReach(found, self.cursorReachOf(f.ty, crossed, hit_seen));
            if (found == best) break;
        }
        return found;
    }

    /// Holding cursor storage is the stronger fact: a value that holds one list
    /// and addresses another is refused wherever either alone is.
    fn strongerReach(a: CursorReach, b: CursorReach) CursorReach {
        if (a == .owned or b == .owned) return .owned;
        if (a == .borrowed or b == .borrowed) return .borrowed;
        return .none;
    }

    /// Member count of an aggregate type: struct/union fields, enum
    /// variants, or array/vector length. Returns null for a type that has no
    /// member count (a scalar, pointer, the `unresolved` sentinel, …) — so a
    /// caller bails loudly rather than reading a silent 0. The comptime
    /// compiler-API reflection reader `type_field_count` rides on this (both the
    /// `compiler_lib` handler and the comptime VM call it, so the two paths can
    /// never drift). Out-of-range ids return null, not a panic.
    pub fn memberCount(self: *const TypeTable, id: TypeId) ?i64 {
        if (id.index() >= self.infos.items.len) return null;
        return switch (self.get(id)) {
            .@"struct" => |s| @intCast(s.fields.len),
            .@"union" => |u| @intCast(u.fields.len),
            .@"enum" => |e| @intCast(e.variants.len),
            .array => |a| @intCast(a.length),
            .vector => |v| @intCast(v.length),
            else => null,
        };
    }

    /// Nominal name of a named type (struct / union / enum /
    /// error-set / protocol), or null for an unnamed type (scalar, pointer,
    /// slice, …) or an out-of-range id. Backs the `type_nominal_name` comptime
    /// compiler-API reader (the `compiler_lib` handler + VM both call it — no drift).
    /// (Distinct from `typeName` below, which renders a display string for any
    /// type; this returns the interned nominal-name handle for NAMED types only.)
    pub fn nominalName(self: *const TypeTable, id: TypeId) ?StringId {
        if (id.index() >= self.infos.items.len) return null;
        return switch (self.get(id)) {
            .@"struct" => |s| s.name,
            .@"union" => |u| u.name,
            .@"enum" => |e| e.name,
            .@"error" => |e| e.name,
            .protocol => |p| p.name,
            else => null,
        };
    }

    /// Name of member `idx` of an aggregate: a struct/union field name or an
    /// enum variant name. Null for a negative / out-of-range `idx`
    /// or a type with no named members. Backs the `type_field_name` reader.
    pub fn memberName(self: *const TypeTable, id: TypeId, idx: i64) ?StringId {
        if (idx < 0 or id.index() >= self.infos.items.len) return null;
        const i: usize = @intCast(idx);
        return switch (self.get(id)) {
            .@"struct" => |s| if (i < s.fields.len) s.fields[i].name else null,
            .@"union" => |u| if (i < u.fields.len) u.fields[i].name else null,
            .@"enum" => |e| if (i < e.variants.len) e.variants[i].name else null,
            else => null,
        };
    }

    /// Type of member `idx` of an aggregate: a struct/union field type, an enum
    /// variant's payload (`void` when it carries none), an array/vector element
    /// type, or row 0 as the slice element or the optional child. Null for a
    /// negative / out-of-range `idx` or a type with no member types. Backs the
    /// `type_field_type` reader.
    pub fn memberType(self: *const TypeTable, id: TypeId, idx: i64) ?TypeId {
        if (idx < 0 or id.index() >= self.infos.items.len) return null;
        const i: usize = @intCast(idx);
        return switch (self.get(id)) {
            .@"struct" => |s| if (i < s.fields.len) s.fields[i].ty else null,
            .@"union" => |u| if (i < u.fields.len) u.fields[i].ty else null,
            .@"enum" => |e| if (i < e.variants.len) e.variants[i].payload else null,
            .array => |a| if (i < a.length) a.element else null,
            .vector => |v| if (i < v.length) v.element else null,
            .slice => |sl| if (i == 0) sl.element else null,
            .optional => |o| if (i == 0) o.child else null,
            else => null,
        };
    }

    /// Byte stride between the members of a STRIDED kind — array elements and
    /// vector lanes share one member type and step by its size, so their
    /// runtime member tables hold a single row and the reader scales it by the
    /// index. Null for a kind that tables each member on its own row.
    pub fn memberStride(self: *const TypeTable, id: TypeId) ?i64 {
        if (id.index() >= self.infos.items.len) return null;
        return switch (self.get(id)) {
            .array => |a| @intCast(self.typeSizeBytes(a.element)),
            .vector => |v| @intCast(self.typeSizeBytes(v.element)),
            else => null,
        };
    }

    /// Row count of the runtime member tables for `id` — `memberCount` where
    /// a count exists, ONE row for a strided kind and for the kinds that
    /// answer a member TYPE without a static count (slice element / optional
    /// child at row 0).
    /// Null → the type gets a null master-table slot. Every runtime member
    /// table (names / types / offsets) and the GEP sizing on its readers
    /// derive from THIS, so a kind that answers `memberType` can never meet
    /// a null or short row.
    pub fn memberTableLen(self: *const TypeTable, id: TypeId) ?i64 {
        if (self.memberCount(id)) |n| return if (self.memberStride(id) != null) @min(n, 1) else n;
        if (self.memberType(id, 0) != null) return 1;
        return null;
    }

    /// Byte offset of member `idx` inside a value of type `id` — the single
    /// source of truth behind the reflected `.offset` (static fold, the runtime
    /// `__sx_field_offset_ptrs` tables, and the VM's `rt_field_offset`), so
    /// the three can never drift. Struct members use the same aligned
    /// walk `typeSizeBytes` lays out. A payload enum answers its PAYLOAD
    /// offset (the header size — identical for every variant); a
    /// union's arms all overlay at 0; array elements and vector lanes stride
    /// by their element size. Null for a type without addressable members or
    /// an out-of-range `idx`.
    pub fn memberOffsetBytes(self: *const TypeTable, id: TypeId, idx: i64) ?usize {
        if (idx < 0 or id.index() >= self.infos.items.len or id.isBuiltin()) return null;
        const i: usize = @intCast(idx);
        switch (self.get(id)) {
            .@"struct" => |s| {
                if (i >= s.fields.len) return null;
                var off: usize = 0;
                for (s.fields[0 .. i + 1], 0..) |f, m| {
                    off = std.mem.alignForward(usize, off, self.typeAlignBytes(f.ty));
                    if (m == i) return off;
                    off += self.typeSizeBytes(f.ty);
                }
                unreachable;
            },
            .@"union" => |u| return if (i < u.fields.len) 0 else null,
            .@"enum" => |e| {
                if (i >= e.variants.len or !e.hasPayload()) return null;
                return self.payloadOffset(e);
            },
            .array => |a| return if (i < a.length) i * self.typeSizeBytes(a.element) else null,
            .vector => |v| return if (i < v.length) i * self.typeSizeBytes(v.element) else null,
            else => return null,
        }
    }

    /// The byte offset of a payload-carrying enum's payload area: after the
    /// tag, or after every field but the last of a stated layout.
    pub fn payloadOffset(self: *const TypeTable, e: TypeInfo.EnumInfo) usize {
        if (e.layout) |lt| {
            const li = self.get(lt);
            if (li == .@"struct" and li.@"struct".fields.len > 1) {
                var header: usize = 0;
                for (li.@"struct".fields[0 .. li.@"struct".fields.len - 1]) |f| header += self.typeSizeBytes(f.ty);
                return header;
            }
        }
        return self.typeSizeBytes(e.tag_type);
    }

    /// Stable kind discriminant of a type, for comptime reflection branching.
    /// TOTAL (never fails): an unnamed / non-aggregate type or an out-of-range id
    /// is `other` (0). Codes are compiler-owned and stable — NOT tied to any sx
    /// enum's declaration order; the sx side maps them. Backs the `type_kind`
    /// reader.
    ///   0 other · 1 struct · 2 enum
    ///   5 union · 6 array · 7 vector · 8 error
    pub fn kindCode(self: *const TypeTable, id: TypeId) i64 {
        if (id.index() >= self.infos.items.len) return 0;
        return switch (self.get(id)) {
            .@"struct" => 1,
            .@"enum" => 2,
            .@"union" => 5,
            .array => 6,
            .vector => 7,
            .@"error" => 8,
            else => 0,
        };
    }

    /// Integer value of variant `idx`: its explicit value when the enum
    /// declares one (custom values, flags, explicit tags), else
    /// its ordinal. Null for a non-variant type, a negative / out-of-range
    /// `idx`, or an out-of-range id. The single value source behind the
    /// reflected `.value` — the static fold, the `__sx_type_infos` records,
    /// and the comptime VM's record builder — so the three can never drift.
    /// Backs the `type_field_value` reader too.
    pub fn memberValue(self: *const TypeTable, id: TypeId, idx: i64) ?i64 {
        if (idx < 0 or id.index() >= self.infos.items.len) return null;
        const i: usize = @intCast(idx);
        return switch (self.get(id)) {
            .@"enum" => |e| blk: {
                if (i >= e.variants.len) break :blk null;
                if (e.values) |vals| if (i < vals.len) break :blk vals[i];
                break :blk @intCast(i); // ordinal default
            },
            else => null,
        };
    }

    /// The type a runtime variant read views the tag word of a value of type
    /// `id` as. Null for a non-variant kind. Feeds the
    /// `__sx_variant_tag_types` runtime table.
    pub fn variantTagType(self: *const TypeTable, id: TypeId) ?TypeId {
        if (id.index() >= self.infos.items.len or id.isBuiltin()) return null;
        return switch (self.get(id)) {
            .@"enum" => |e| e.tag_type,
            else => null,
        };
    }

    /// Source-sensitive variant of `findByName`: asserts at most one named type
    /// matches, then returns it (or null). Quarantines the global first-match
    /// scan — new resolver code that must not silently pick a first-of-many
    /// author uses this so a same-name collision trips the assert instead of
    /// resolving arbitrarily.
    pub fn findUniqueByName(self: *const TypeTable, name: StringId) ?TypeId {
        var found: ?TypeId = null;
        for (self.infos.items, 0..) |info, i| {
            if (indexedName(info) == name) {
                std.debug.assert(found == null);
                found = TypeId.fromIndex(@intCast(i));
            }
        }
        return found;
    }

    // ── Convenience constructors ────────────────────────────────────────

    pub fn ptrTo(self: *TypeTable, pointee: TypeId) TypeId {
        return self.intern(.{ .pointer = .{ .pointee = pointee } });
    }

    pub fn manyPtrTo(self: *TypeTable, element: TypeId) TypeId {
        return self.intern(.{ .many_pointer = .{ .element = element } });
    }

    pub fn manyPtrToSentinel(self: *TypeTable, element: TypeId, sentinel: ?i64) TypeId {
        return self.intern(.{ .many_pointer = .{ .element = element, .sentinel = sentinel } });
    }

    pub fn sliceOf(self: *TypeTable, element: TypeId) TypeId {
        return self.intern(.{ .slice = .{ .element = element } });
    }

    pub fn sliceOfSentinel(self: *TypeTable, element: TypeId, sentinel: ?i64) TypeId {
        return self.intern(.{ .slice = .{ .element = element, .sentinel = sentinel } });
    }

    pub fn sliceOfLen(self: *TypeTable, element: TypeId, len_type: TypeId) TypeId {
        return self.intern(.{ .slice = .{ .element = element, .len_type = len_type } });
    }

    /// The slice shape of `ty`. Null for every other type.
    pub fn sliceInfoOf(self: *const TypeTable, ty: TypeId) ?TypeInfo.SliceInfo {
        if (ty.index() >= self.infos.items.len) return null;
        return switch (self.get(ty)) {
            .slice => |s| s,
            else => null,
        };
    }

    /// The `X` of a `[N:X]T`, `[:X]T` or `[*:X]T`. Null for every other type.
    pub fn sentinelOf(self: *const TypeTable, ty: TypeId) ?i64 {
        if (self.sliceInfoOf(ty)) |s| return s.sentinel;
        if (ty.isBuiltin()) return null;
        return switch (self.get(ty)) {
            .array => |a| a.sentinel,
            .many_pointer => |p| p.sentinel,
            else => null,
        };
    }

    /// The type of a fat pointer's length word: a slice's declared `Len`,
    /// `i64` for every other container whose `.len` is a count.
    pub fn lenTypeOf(self: *const TypeTable, ty: TypeId) TypeId {
        if (ty.isBuiltin()) return .i64;
        return switch (self.get(ty)) {
            .slice => |s| s.len_type,
            else => .i64,
        };
    }

    /// The integer type of `width` bits and `signed`ness. The eight reserved
    /// widths are their builtin slots; every other width interns into a user
    /// slot.
    pub fn internInteger(self: *TypeTable, width: u8, signed: bool) TypeId {
        if (canonicalInt(width, signed)) |id| return id;
        return self.intern(if (signed) .{ .signed = width } else .{ .unsigned = width });
    }

    /// The layout of `ty`, or null when `ty` is not an integer (`bool` is not
    /// one). `usize`/`isize` answer the target pointer width. THE integer
    /// classifier — width, signedness, limits and `is int` all read it, so no
    /// two of them can disagree about what an integer is.
    pub fn integerLayout(self: *const TypeTable, ty: TypeId) ?IntLayout {
        return switch (ty) {
            .i8 => .{ .width = 8, .signed = true },
            .i16 => .{ .width = 16, .signed = true },
            .i32 => .{ .width = 32, .signed = true },
            .i64 => .{ .width = 64, .signed = true },
            .u8 => .{ .width = 8, .signed = false },
            .u16 => .{ .width = 16, .signed = false },
            .u32 => .{ .width = 32, .signed = false },
            .u64 => .{ .width = 64, .signed = false },
            .isize => .{ .width = self.pointer_size * 8, .signed = true },
            .usize => .{ .width = self.pointer_size * 8, .signed = false },
            else => if (ty.isBuiltin()) null else switch (self.get(ty)) {
                .signed => |w| .{ .width = w, .signed = true },
                .unsigned => |w| .{ .width = w, .signed = false },
                else => null,
            },
        };
    }

    /// The integer layout a value of `ty` has in a register and in storage: an
    /// integer's own, and the tag type's of a payload-free enum without a
    /// stated layout, which is its tag word.
    pub fn wordLayout(self: *const TypeTable, ty: TypeId) ?IntLayout {
        if (self.integerLayout(ty)) |layout| return layout;
        if (ty.isBuiltin()) return null;
        return switch (self.get(ty)) {
            .@"enum" => |e| if (!e.hasPayload() and e.layout == null) self.integerLayout(e.tag_type) else null,
            else => null,
        };
    }

    /// How tag `tag` of an enum with tag type `tag_type` sits in storage.
    pub fn tagStorageWord(self: *const TypeTable, tag_type: TypeId, tag: i64) u64 {
        return self.integerLayout(tag_type).?.storageWord(@bitCast(tag));
    }

    pub fn integerLaneLayout(self: *const TypeTable, ty: TypeId) ?IntLayout {
        if (!ty.isBuiltin()) {
            const info = self.get(ty);
            if (info == .vector) return self.integerLayout(info.vector.element);
        }
        return self.integerLayout(ty);
    }

    /// `<IntType>.min` / `.max` as a raw `i64` bit pattern (see
    /// `IntLayout.limit`), or null when `ty` is not an integer.
    pub fn integerLimit(self: *const TypeTable, ty: TypeId, want_max: bool) ?i64 {
        const layout = self.integerLayout(ty) orelse return null;
        return layout.limit(want_max);
    }

    /// `<IntType>.min` / `.max` as an exact integer, or null when `ty` is not
    /// an integer.
    pub fn integerBound(self: *const TypeTable, ty: TypeId, want_max: bool) ?i128 {
        const layout = self.integerLayout(ty) orelse return null;
        return layout.bound(want_max);
    }

    /// The largest count a length word of type `len_ty` can carry. Signed
    /// `Len` stops at the signed maximum (`2^(w-1)-1`), not the storage
    /// width. Null when `len_ty` is not an integer type.
    pub fn lenWordMax(self: *const TypeTable, len_ty: TypeId) ?u64 {
        return @bitCast(self.integerLimit(len_ty, true) orelse return null);
    }

    /// True when count `n` is representable in `len_ty`.
    pub fn lenFitsWord(self: *const TypeTable, len_ty: TypeId, n: u64) bool {
        return n <= (self.lenWordMax(len_ty) orelse return true);
    }

    /// True when every count `src` can hold also fits `dst`.
    pub fn lenWordContains(self: *const TypeTable, dst: TypeId, src: TypeId) bool {
        const src_max = self.lenWordMax(src) orelse return true;
        const dst_max = self.lenWordMax(dst) orelse return true;
        return dst_max >= src_max;
    }

    /// Byte offset and width of a fat pointer's length word, for a raw
    /// `{ptr, Len}` read/write that bypasses the struct layout walk.
    pub fn fatLenField(self: *const TypeTable, len_type: TypeId) struct { offset: usize, size: usize } {
        const size = self.typeSizeBytes(len_type);
        const alignment = self.typeAlignBytes(len_type);
        const offset = (self.pointer_size + alignment - 1) & ~(alignment - 1);
        return .{ .offset = offset, .size = size };
    }

    /// A fat pointer's length word: the bit width, signedness and header
    /// byte offset of its count.
    pub const LenWord = struct {
        bits: u32,
        signed: bool,
        offset: usize,

        /// The byte span a raw read/write of the count must cover.
        pub fn byteWidth(self: LenWord) usize {
            return (self.bits + 7) / 8;
        }
    };

    /// The length word of `id`, or null when `id` carries no fat pointer.
    /// The kind decides — `lenTypeOf` answers `i64` for every kind, so it
    /// cannot.
    pub fn lenWordOf(self: *const TypeTable, id: TypeId) ?LenWord {
        if (id.index() >= self.infos.items.len) return null;
        if (self.get(id) != .slice) return null;
        const len_ty = self.lenTypeOf(id);
        const layout = self.integerLayout(len_ty) orelse IntLayout{ .width = 64, .signed = true };
        return .{
            .bits = layout.width,
            .signed = layout.signed,
            .offset = self.fatLenField(len_ty).offset,
        };
    }

    /// `lenWordOf` packed into one row: bits 0..7 the count's BIT width,
    /// bit 8 its signedness, bits 16..31 its byte offset in the header.
    /// 0 for a kind that carries no fat pointer. Feeds the
    /// `__sx_slice_len_infos` runtime table.
    pub fn sliceLenInfo(self: *const TypeTable, id: TypeId) i64 {
        const lw = self.lenWordOf(id) orelse return 0;
        return @as(i64, lw.bits) |
            (@as(i64, @intFromBool(lw.signed)) << 8) |
            (@as(i64, @intCast(lw.offset)) << 16);
    }

    pub fn optionalShape(self: *const TypeTable, child: TypeId) OptionalShape {
        if (child.index() >= self.infos.items.len) return .flag;
        return switch (self.get(child)) {
            .pointer, .many_pointer, .function, .closure => .pointer_word,
            .slice => .slice,
            .@"struct" => |s| if (s.is_protocol) .pointer_word else .flag,
            .signed, .unsigned => |w| if (w < intAbiBytes(w) * 8) .high_bit else .flag,
            else => .flag,
        };
    }

    /// The storage word of a null `.high_bit` optional over `child`: the high
    /// bit alone.
    pub fn optionalNullWord(self: *const TypeTable, child: TypeId) u64 {
        return @as(u64, 1) << @intCast(self.typeSizeBytes(child) * 8 - 1);
    }

    /// The length word of a null `.slice` optional over `child`: the high bit
    /// of the length alone.
    pub fn optionalNullLen(self: *const TypeTable, child: TypeId) u64 {
        return @as(u64, 1) << @intCast(self.lenWordOf(child).?.bits - 1);
    }

    /// How `@inner` reads presence out of a boxed `id`, packed into one row:
    /// bits 0..7 the `OptionalShape` code, bits 8..31 the byte offset of the
    /// byte it reads — the has_value flag, the storage word's high byte, or
    /// the byte that holds the high bit of a slice's length — and, for a
    /// slice, bits 32..39 the index of that bit in its byte. Null for a
    /// non-optional kind. Feeds the `__sx_optional_probes` runtime table.
    pub fn optionalProbe(self: *const TypeTable, id: TypeId) ?i64 {
        if (id.index() >= self.infos.items.len) return null;
        const info = self.get(id);
        if (info != .optional) return null;
        const child = info.optional.child;
        const shape = self.optionalShape(child);
        const offset: usize, const bit: u32 = switch (shape) {
            .flag => .{ self.typeSizeBytes(child), 0 },
            .pointer_word => .{ 0, 0 },
            .high_bit => .{ self.typeSizeBytes(child) - 1, 0 },
            .slice => blk: {
                const lw = self.lenWordOf(child).?;
                break :blk .{ lw.offset + (lw.bits - 1) / 8, (lw.bits - 1) % 8 };
            },
        };
        return @as(i64, @intFromEnum(shape)) | (@as(i64, @intCast(offset)) << 8) | (@as(i64, bit) << 32);
    }

    pub fn arrayOf(self: *TypeTable, element: TypeId, length: u32) TypeId {
        return self.intern(.{ .array = .{ .element = element, .length = length } });
    }

    pub fn arrayOfSentinel(self: *TypeTable, element: TypeId, length: u32, sentinel: ?i64) TypeId {
        return self.intern(.{ .array = .{ .element = element, .length = length, .sentinel = sentinel } });
    }

    pub fn optionalOf(self: *TypeTable, child: TypeId) TypeId {
        return self.intern(.{ .optional = .{ .child = child } });
    }

    pub fn functionType(self: *TypeTable, params: []const TypeId, ret: TypeId) TypeId {
        return self.functionTypeCC(params, ret, .default);
    }

    pub fn functionTypeCC(self: *TypeTable, params: []const TypeId, ret: TypeId, cc: TypeInfo.CallConv) TypeId {
        return self.functionTypeVariadic(params, ret, cc, false);
    }

    /// `params` is the FIXED prefix when `is_c_variadic` is set — the `...`
    /// tail binds no slot of its own.
    pub fn functionTypeVariadic(self: *TypeTable, params: []const TypeId, ret: TypeId, cc: TypeInfo.CallConv, is_c_variadic: bool) TypeId {
        const owned_params = self.slice_arena.allocator().dupe(TypeId, params) catch unreachable;
        return self.intern(.{ .function = .{
            .params = owned_params,
            .ret = ret,
            .call_conv = cc,
            .is_c_variadic = is_c_variadic,
        } });
    }

    pub fn functionTypePack(self: *TypeTable, params: []const TypeId, ret: TypeId, cc: TypeInfo.CallConv, pack_start: u32) TypeId {
        const owned_params = self.slice_arena.allocator().dupe(TypeId, params) catch unreachable;
        return self.intern(.{ .function = .{ .params = owned_params, .ret = ret, .call_conv = cc, .pack_start = pack_start } });
    }

    pub fn closureType(self: *TypeTable, params: []const TypeId, ret: TypeId) TypeId {
        const owned_params = self.slice_arena.allocator().dupe(TypeId, params) catch unreachable;
        return self.intern(.{ .closure = .{ .params = owned_params, .ret = ret } });
    }

    /// The `@Init(target)` FORMATION REQUEST (spec §5.2): what a
    /// `$I/@Init(target)` parameter resolves to while its binder is still
    /// unbound. No value ever has this type — an argument at such a parameter
    /// forms (or passes through) into a per-site implementor.
    pub fn initPlanType(self: *TypeTable, target: TypeId) TypeId {
        return self.initImplementorType(target, 0);
    }

    /// The `@Init(target)` implementor minted for formation site `site`
    /// (nonzero). Shares the closure representation: `{fnPtr, env}` calling
    /// `(dest: *target)`, so the site costs no storage.
    pub fn initImplementorType(self: *TypeTable, target: TypeId, site: u32) TypeId {
        const owned_params = self.slice_arena.allocator().dupe(TypeId, &.{self.ptrTo(target)}) catch unreachable;
        return self.intern(.{ .closure = .{
            .params = owned_params,
            .ret = .void,
            .init_target = target,
            .init_site = site,
        } });
    }

    /// The `T` of an `@Init(T)`, or null for any other type (including an
    /// ordinary `Closure(*T)`). THE single init-type classifier.
    pub fn initTarget(self: *const TypeTable, ty: TypeId) ?TypeId {
        if (ty.isBuiltin()) return null;
        const info = self.get(ty);
        if (info != .closure) return null;
        return info.closure.init_target;
    }

    /// The formation site an `@Init(T)` was minted for: nonzero for an
    /// implementor, `0` for the formation request, null for any other type.
    pub fn initSiteOf(self: *const TypeTable, ty: TypeId) ?u32 {
        if (ty.isBuiltin()) return null;
        const info = self.get(ty);
        if (info != .closure) return null;
        if (info.closure.init_target == null) return null;
        return info.closure.init_site;
    }

    /// The `@BuildBlock(protocol)` FORMATION REQUEST (spec §7): what a
    /// `$B/@BuildBlock(protocol)` parameter resolves to before a trailing block
    /// is formed against it. The empty closure shape carries no value.
    pub fn buildBlockType(self: *TypeTable, protocol: TypeId) TypeId {
        return self.intern(.{ .closure = .{ .params = &.{}, .ret = .void, .build_protocol = protocol } });
    }

    /// The `@BuildBlock(protocol)` implementor minted for formation site `site`
    /// (nonzero): a nominal struct holding the by-reference capture environment
    /// of the frame that formed it, and nothing else. The block's BODY belongs
    /// to the site (`Lowering.block_sites`), so it costs no storage, and `run`
    /// replays it wherever the value is received.
    ///
    /// Every site displays as `@BuildBlock(P)` and is distinguished by its
    /// nominal id, so two blocks over one `P` are distinct types that print the
    /// same way — the `@Init` rule (`initImplementorType`) for the same reason.
    pub fn buildBlockImplementorType(self: *TypeTable, protocol: TypeId, site: u32) TypeId {
        const fields = self.slice_arena.allocator().dupe(TypeInfo.StructInfo.Field, &.{.{
            .name = self.internString(block_env_field),
            .ty = self.ptrTo(.void),
        }}) catch unreachable;
        const name = std.fmt.allocPrint(self.alloc, "@BuildBlock({s})", .{self.formatTypeName(self.alloc, protocol, null)}) catch "@BuildBlock";
        return self.intern(.{ .@"struct" = .{
            .name = self.internString(name),
            .fields = fields,
            .nominal_id = site,
        } });
    }

    /// The field a block implementor carries its capture environment in. Named
    /// unspellably: the struct has no declaration, so nothing may reach it.
    pub const block_env_field = "__block_env";

    /// The `P` of an `@BuildBlock(P)` FORMATION REQUEST, or null for anything
    /// else — an implementor included, which is classified by
    /// `Lowering.blockSiteOf` instead.
    pub fn buildProtocol(self: *const TypeTable, ty: TypeId) ?TypeId {
        if (ty.isBuiltin()) return null;
        const info = self.get(ty);
        if (info != .closure) return null;
        return info.closure.build_protocol;
    }

    /// The formation site of a block implementor: its nominal id, or null when
    /// `ty` is not one. A struct named `@BuildBlock(…)` has no declaration, so
    /// the name is proof the compiler minted it.
    pub fn blockSite(self: *const TypeTable, ty: TypeId) ?u32 {
        if (ty.isBuiltin()) return null;
        const info = self.get(ty);
        if (info != .@"struct") return null;
        if (info.@"struct".nominal_id == 0) return null;
        const name = self.getString(info.@"struct".name);
        if (!std.mem.startsWith(u8, name, "@BuildBlock(")) return null;
        return info.@"struct".nominal_id;
    }

    pub fn closureTypePack(self: *TypeTable, params: []const TypeId, ret: TypeId, pack_start: u32) TypeId {
        const owned_params = self.slice_arena.allocator().dupe(TypeId, params) catch unreachable;
        return self.intern(.{ .closure = .{ .params = owned_params, .ret = ret, .pack_start = pack_start } });
    }

    pub fn vectorOf(self: *TypeTable, element: TypeId, length: u32) TypeId {
        return self.intern(.{ .vector = .{ .element = element, .length = length } });
    }

    /// A `@Vector(N, bool)`, the value of a comparison of vectors.
    pub fn isBoolVector(self: *const TypeTable, ty: TypeId) bool {
        if (ty.isBuiltin()) return false;
        const info = self.get(ty);
        return info == .vector and info.vector.element == .bool;
    }

    /// Construct (and intern) a heterogeneous pack type from an ordered
    /// element-type list. `elements.len == 0` yields the empty pack.
    pub fn packType(self: *TypeTable, elements: []const TypeId) TypeId {
        const owned = self.slice_arena.allocator().dupe(TypeId, elements) catch unreachable;
        return self.intern(.{ .pack = .{ .elements = owned } });
    }

    /// The owner id of the error-set declaration at `decl`, spelled `name`.
    pub fn internErrorOwner(self: *TypeTable, decl: *const anyopaque, name: StringId) u32 {
        return self.tags.internOwner(self.alloc, decl, name);
    }

    pub fn setOwnerSource(self: *TypeTable, owner: u32, source: StringId) void {
        self.tags.setOwnerSource(owner, source);
    }

    pub fn internMember(self: *TypeTable, owner: u32, name: []const u8) u32 {
        return self.tags.intern(self.alloc, owner, name);
    }

    /// Look up a member's name from its id.
    pub fn getTagName(self: *const TypeTable, id: u32) []const u8 {
        return self.tags.getName(id);
    }

    /// Record the payload type `Member: T` declares.
    pub fn setMemberPayload(self: *TypeTable, member: u32, payload: TypeId) void {
        self.tags.setPayload(member, payload);
    }

    /// A member's declared payload type; `.void` when it carries none.
    pub fn memberPayload(self: *const TypeTable, member: u32) TypeId {
        return self.tags.payloadOf(member);
    }

    /// Bind the error `ty` its declaration `decl` interns to, so a live member
    /// of it answers `.set` with that error.
    pub fn setErrorOwnerType(self: *TypeTable, decl: *const anyopaque, ty: TypeId) void {
        const owner = self.tags.owner_ids.get(decl) orelse return;
        self.tags.setOwnerType(owner, ty);
    }

    /// The error that declares `member`; `.void` for a member named with no
    /// set in hand.
    pub fn memberOwnerType(self: *const TypeTable, member: u32) TypeId {
        return self.tags.ownerType(self.tags.ownerOf(member));
    }

    /// `Owner.Member` — the spelling a live member renders as, owned by `alloc`.
    pub fn memberQualifiedName(self: *const TypeTable, alloc: Allocator, member: u32) []const u8 {
        const own = self.tags.ownerName(self.tags.ownerOf(member));
        const name = self.getTagName(member);
        if (own == .empty) return alloc.dupe(u8, name) catch unreachable;
        return std.fmt.allocPrint(alloc, "{s}.{s}", .{ self.getString(own), name }) catch unreachable;
    }

    /// The bytes a channel over `tags` reserves for a payload: the widest
    /// declared member payload, 0 when every member is payload-free.
    pub fn errorChannelPayloadBytes(self: *const TypeTable, tags: []const u32) usize {
        var widest: usize = 0;
        for (tags) |m| {
            const sz = self.typeSizeBytes(self.memberPayload(m));
            if (sz > widest) widest = sz;
        }
        return widest;
    }

    /// The payload bytes the channel `ty` reserves, 0 when `ty` is no channel
    /// at all or every member of it is payload-free.
    pub fn channelPayloadBytes(self: *const TypeTable, ty: TypeId) usize {
        if (ty.isBuiltin()) return 0;
        const info = self.get(ty);
        if (info != .@"error") return 0;
        return self.errorChannelPayloadBytes(info.@"error".tags);
    }

    /// Whether a channel over `ty` reserves payload bytes for its members.
    pub fn isPayloadCarryingChannel(self: *const TypeTable, ty: TypeId) bool {
        return self.channelPayloadBytes(ty) > 0;
    }

    /// What a name spells in an error set: one member, none, or — a channel
    /// composes sets that may each intern the spelling — more than one.
    pub const SetMember = union(enum) {
        one: u32,
        none,
        ambiguous,
    };

    /// The member `name` names in error set `set`.
    pub fn errorSetMember(self: *const TypeTable, set: TypeId, name: []const u8) SetMember {
        if (set.isBuiltin()) return .none;
        const info = self.get(set);
        if (info != .@"error") return .none;
        var found: ?u32 = null;
        for (info.@"error".tags) |id| {
            if (!std.mem.eql(u8, self.getTagName(id), name)) continue;
            if (found != null) return .ambiguous;
            found = id;
        }
        return if (found) |id| .{ .one = id } else .none;
    }

    /// The spelling a channel holding `members` renders as: the owning
    /// declaration's name when every member shares one owner, else the
    /// `|`-joined `Owner.Member` list.
    pub fn errorSetDisplayName(self: *TypeTable, members: []const u32) StringId {
        const owner = self.tags.ownerOf(members[0]);
        var single = owner != TagRegistry.anonymous_owner;
        for (members[1..]) |m| {
            if (self.tags.ownerOf(m) != owner) single = false;
        }
        if (single) return self.tags.ownerName(owner);
        var spelling = std.ArrayList(u8).empty;
        defer spelling.deinit(self.alloc);
        for (members, 0..) |m, i| {
            if (i > 0) spelling.appendSlice(self.alloc, " | ") catch unreachable;
            const own = self.tags.ownerName(self.tags.ownerOf(m));
            if (own != .empty) {
                spelling.appendSlice(self.alloc, self.getString(own)) catch unreachable;
                spelling.append(self.alloc, '.') catch unreachable;
            }
            spelling.appendSlice(self.alloc, self.getTagName(m)) catch unreachable;
        }
        return self.internString(spelling.items);
    }

    /// The spelling of the set with no members.
    pub const empty_set_spelling = "error {}";

    /// The error body over `member_ids`. Identity is the member set —
    /// sorted and deduped here — and the display spelling is derived from it.
    /// With no members, `spelling` identifies the body, and `.empty` is the
    /// empty set.
    pub fn errorSetInfo(self: *TypeTable, spelling: StringId, member_ids: []const u32) TypeInfo {
        const sorted = self.slice_arena.allocator().dupe(u32, member_ids) catch unreachable;
        std.mem.sort(u32, sorted, {}, std.sort.asc(u32));
        var n: usize = 0;
        for (sorted) |m| {
            if (n > 0 and sorted[n - 1] == m) continue;
            sorted[n] = m;
            n += 1;
        }
        const owned = sorted[0..n];
        const name = if (n > 0)
            self.errorSetDisplayName(owned)
        else if (spelling == .empty)
            self.internString(empty_set_spelling)
        else
            spelling;
        return .{ .@"error" = .{ .name = name, .tags = owned } };
    }

    /// Construct (and intern) an error channel from its member ids.
    pub fn errorSetType(self: *TypeTable, spelling: StringId, member_ids: []const u32) TypeId {
        return self.intern(self.errorSetInfo(spelling, member_ids));
    }

    /// The members `id` reflects as an error, or null when it is not one.
    pub fn reflectedErrorMembers(self: *const TypeTable, id: TypeId) ?[]const u32 {
        if (id.isBuiltin() or id.index() >= self.infos.items.len) return null;
        return switch (self.get(id)) {
            .@"error" => |e| e.tags,
            else => null,
        };
    }

    /// The spelling of the DYNAMIC channel. `!` is not legal in a type or
    /// identifier name, so this cannot collide with a user-declared set — nor
    /// with the bare-`!` placeholder a written fn-type spelling carries.
    pub const dyn_channel_spelling = "!dyn";

    /// The set with no members, `error {}`.
    pub fn emptyErrorSet(self: *TypeTable) TypeId {
        return self.errorSetType(.empty, &.{});
    }

    /// The channel of a declaration whose body escapes through a channel that
    /// cannot be named: member-less, identified by its spelling alone.
    pub fn dynErrorChannel(self: *TypeTable) TypeId {
        return self.errorSetType(self.internString(dyn_channel_spelling), &.{});
    }

    /// Whether a default value of `id` holds a non-zero byte: the `void` an
    /// `any` or a `Type` names, the terminator of a `[N:X]T` with a non-zero
    /// X, or the null of a `.high_bit` or `.slice` optional, directly or under
    /// an element or a field. Zeroed storage IS the default value of every
    /// other type.
    pub fn defaultIsNonZero(self: *const TypeTable, id: TypeId) bool {
        if (id == .any or id == .type_value) return true;
        if (id.isBuiltin()) return false;
        return switch (self.get(id)) {
            .array => |a| (a.sentinel orelse 0) != 0 or self.defaultIsNonZero(a.element),
            .@"struct" => |st| for (st.fields) |f| {
                if (self.defaultIsNonZero(f.ty)) break true;
            } else false,
            .optional => |o| switch (self.optionalShape(o.child)) {
                .high_bit, .slice => true,
                .flag, .pointer_word => false,
            },
            else => false,
        };
    }

    /// Size in bytes for a type (pointer-sized = 8 on 64-bit).
    pub fn sizeOf(self: *const TypeTable, id: TypeId) u32 {
        const info = self.get(id);
        return switch (info) {
            .void, .noreturn => 0,
            .bool => 1,
            .signed => |w| @max(1, w / 8),
            .unsigned => |w| @max(1, w / 8),
            .f32 => 4,
            .f64 => 8,
            .pointer, .many_pointer, .function => 8,
            .closure => 16, // {fnPtr, env}
            .optional => |opt| switch (self.optionalShape(opt.child)) {
                // Discriminated form: payload + has_value flag (8-aligned).
                .flag => self.sizeOf(opt.child) + 8,
                .pointer_word, .high_bit, .slice => self.sizeOf(opt.child),
            },
            .slice => 16, // {ptr, len} — both words round up to 8 in this model
            .array => |arr| arr.storageLen() * self.sizeOf(arr.element),
            .vector => |vec| vec.length * self.sizeOf(vec.element),
            .any => 16, // {type_tag, data_ptr}
            .type_value => 8, // an 8-byte type handle (a `TypeId` in a word), NOT the 16-byte any box
            .@"struct" => |s| {
                var total: u32 = 0;
                for (s.fields) |f| total += @max(self.sizeOf(f.ty), 8);
                return if (total == 0) 8 else total;
            },
            .@"union" => |u| {
                var max_field: u32 = 0;
                for (u.fields) |f| {
                    const sz = self.sizeOf(f.ty);
                    if (sz > max_field) max_field = sz;
                }
                return @max(max_field, 8);
            },
            .@"enum" => |e| {
                if (e.layout) |lt| return self.sizeOf(lt);
                if (!e.hasPayload()) return @max(@as(u32, @intCast(self.typeSizeBytes(e.tag_type))), 8);
                var max_field: u32 = 0;
                for (e.variants) |v| {
                    const sz = self.sizeOf(v.payload);
                    if (sz > max_field) max_field = sz;
                }
                const tag_sz = @as(u32, @intCast(self.typeSizeBytes(e.tag_type)));
                return tag_sz + @max(max_field, 8);
            },
            .failable => |f| self.sizeOf(f.value) + self.sizeOf(f.err),
            .protocol => 24, // {ctx, typeId, vtable}
            .@"error" => |es| @intCast((4 + self.errorChannelPayloadBytes(es.tags) + 3) & ~@as(usize, 3)),
            .usize, .isize => 8, // pointer-sized (this path is not target-aware; see typeSizeBytes)
            // Comptime-only: a pack must be expanded to flat positional args
            // before codegen. Reaching runtime layout means a pack leaked.
            .pack => @panic("pack type has no runtime layout (comptime-only)"),
            // Tripwire: a failed type resolution must have surfaced a
            // diagnostic and aborted before any layout query.
            .unresolved => @panic("unresolved type reached sizeOf — a type resolution failure was not diagnosed/aborted"),
        };
    }

    /// Compute the ABI size in bytes for a type, matching LLVM's struct layout rules.
    /// This is the authoritative size computation used for closure env sizing;
    /// `LLVMEmitter.verifySizes` cross-checks it against LLVMABISizeOfType.
    fn intAbiBytes(w: u16) usize {
        // LLVM ABI size for iN: round w up to the next power of 2, then /8.
        // Sub-byte widths (i1, i2, ..., i7) are 1 byte.
        if (w <= 8) return 1;
        if (w <= 16) return 2;
        if (w <= 32) return 4;
        return 8;
    }

    /// True iff `ty` is an integer — a builtin width, `usize`/`isize`, or an
    /// interned arbitrary-width int. `bool` is not one.
    pub fn isIntegerType(self: *const TypeTable, ty: TypeId) bool {
        return self.integerLayout(ty) != null;
    }

    /// True iff a value of `ty` fills its storage, so two values are equal
    /// exactly when their bytes are: `bool` and the integers whose width is
    /// their ABI size. `@int(24)` occupies 4 bytes whose top byte is
    /// unspecified.
    pub fn bytesAreValue(self: *const TypeTable, ty: TypeId) bool {
        if (ty == .bool) return true;
        const layout = self.integerLayout(ty) orelse return false;
        return layout.width == self.typeSizeBytes(ty) * 8;
    }

    /// True iff `ty` is an unsigned integer. Canonical signedness query for
    /// reflection (`type_is_unsigned`) and the `{}` formatter so a u64 value
    /// renders as unsigned decimal rather than the i64 reinterpretation.
    pub fn isUnsignedInt(self: *const TypeTable, ty: TypeId) bool {
        const layout = self.integerLayout(ty) orelse return false;
        return !layout.signed;
    }

    /// Whether `ty` belongs to `category`. An interface's backing struct is not
    /// a `struct`, and a container over `.unresolved` is the residue of a failed
    /// resolution that no value has, so it belongs to no category.
    pub fn inCategory(self: *const TypeTable, ty: TypeId, category: TypeCategory) bool {
        const info = self.get(ty);
        return switch (category) {
            .int => self.integerLayout(ty) != null,
            .signed, .unsigned => if (self.integerLayout(ty)) |layout| layout.signed == (category == .signed) else false,
            .@"struct" => info == .@"struct" and !info.@"struct".is_protocol,
            .@"enum" => info == .@"enum",
            .@"union" => info == .@"union",
            .slice => info == .slice and info.slice.element != .unresolved,
            .array => info == .array and info.array.element != .unresolved,
            .pointer => switch (info) {
                .pointer => |p| p.pointee != .unresolved,
                .many_pointer => |m| m.element != .unresolved,
                else => false,
            },
            .vector => info == .vector,
            .optional => info == .optional and info.optional.child != .unresolved,
            .@"error" => info == .@"error",
            .closure => switch (info) {
                .closure => |c| c.ret != .unresolved and std.mem.indexOfScalar(TypeId, c.params, .unresolved) == null,
                else => false,
            },
        };
    }

    /// A union's layout, as C lays it out.
    pub const UnionLayout = struct {
        /// The largest member size rounded up to `alignment`.
        size: usize,
        /// The largest member alignment.
        alignment: usize,
        /// Index of the storage member: the largest alignment, the larger on a
        /// tie, the first on a full tie.
        storage: usize,
    };

    /// The layout of a union with `fields`; null when no member has a size,
    /// and such a union is an 8-byte `[8 x i8]` aligned to 1.
    pub fn unionLayout(self: *const TypeTable, fields: []const TypeInfo.StructInfo.Field) ?UnionLayout {
        var max_size: usize = 0;
        var storage: usize = 0;
        var storage_size: usize = 0;
        var storage_align: usize = 0;
        for (fields, 0..) |f, i| {
            const fs = self.typeSizeBytes(f.ty);
            const fa = self.typeAlignBytes(f.ty);
            max_size = @max(max_size, fs);
            if (fa > storage_align or (fa == storage_align and fs > storage_size)) {
                storage = i;
                storage_size = fs;
                storage_align = fa;
            }
        }
        if (max_size == 0) return null;
        return .{
            .size = (max_size + storage_align - 1) & ~(storage_align - 1),
            .alignment = storage_align,
            .storage = storage,
        };
    }

    pub fn typeSizeBytes(self: *const TypeTable, ty: TypeId) usize {
        const ptr_size: usize = self.pointer_size;
        if (ty == .void) return 0;
        if (ty == .bool) return 1;
        if (ty == .u8 or ty == .i8) return 1;
        if (ty == .u16 or ty == .i16) return 2;
        if (ty == .i32 or ty == .u32 or ty == .f32) return 4;
        if (ty == .i64 or ty == .u64 or ty == .f64) return 8;
        if (ty == .usize or ty == .isize) return ptr_size;
        if (ty == .any) return 16; // {i64 tag, i64 value} — Any boxed layout
        if (ty == .type_value) return 8; // 8-byte type handle (a `TypeId` in a word)
        if (ty.isBuiltin() and self.sliceInfoOf(ty) == null) return ptr_size; // default for unknown builtins
        const info = self.get(ty);
        return switch (info) {
            .pointer, .many_pointer, .function => ptr_size,
            .slice => |s| blk: {
                const la = self.typeAlignBytes(s.len_type);
                const end = self.fatLenField(s.len_type).offset + self.typeSizeBytes(s.len_type);
                const a = @max(ptr_size, la);
                break :blk (end + a - 1) & ~(a - 1);
            },
            .closure => 2 * ptr_size, // {fnPtr, env_ptr}
            .optional => |o| blk: {
                if (self.optionalShape(o.child) != .flag) break :blk self.typeSizeBytes(o.child);
                const cs = self.typeSizeBytes(o.child);
                const ca = self.typeAlignBytes(o.child);
                // { T, i1 } — i1 goes right after T, then pad to struct alignment
                const unpadded = cs + 1;
                break :blk (unpadded + ca - 1) & ~(ca - 1);
            },
            .@"struct" => |s| blk: {
                var offset: usize = 0;
                var max_a: usize = 1;
                for (s.fields) |f| {
                    const fs = self.typeSizeBytes(f.ty);
                    const fa = self.typeAlignBytes(f.ty);
                    if (fa > max_a) max_a = fa;
                    offset = (offset + fa - 1) & ~(fa - 1);
                    offset += fs;
                }
                break :blk if (offset == 0) 0 else (offset + max_a - 1) & ~(max_a - 1);
            },
            .@"union" => |u| if (self.unionLayout(u.fields)) |l| l.size else 8,

            .array => |a| blk: {
                const elem_size = self.typeSizeBytes(a.element);
                break :blk elem_size * @as(usize, @intCast(a.storageLen()));
            },
            .vector => |v| blk: {
                const elem_size = self.typeSizeBytes(v.element);
                const raw = elem_size * @as(usize, @intCast(v.length));
                // LLVM vectors round ABI size up to next power of 2
                break :blk std.math.ceilPowerOfTwo(usize, raw) catch raw;
            },
            .failable => |f| blk: {
                const end = self.failableErrorOffset(f) + self.typeSizeBytes(f.err);
                break :blk if (end == 0) 0 else std.mem.alignForward(usize, end, self.typeAlignBytes(ty));
            },
            .any => 2 * ptr_size, // {type_tag, data_ptr}
            .protocol => 3 * ptr_size, // {ctx, typeId, vtable}
            // The payload area aligns to 1, so the tag word alone pads the tail.
            .@"error" => |es| (4 + self.errorChannelPayloadBytes(es.tags) + 3) & ~@as(usize, 3),
            .@"enum" => |e| blk: {
                if (e.layout) |lt| break :blk self.typeSizeBytes(lt);
                if (!e.hasPayload()) break :blk self.typeSizeBytes(e.tag_type);
                var max_payload: usize = 0;
                for (e.variants) |v| {
                    const fs = self.typeSizeBytes(v.payload);
                    if (fs > max_payload) max_payload = fs;
                }
                // Mirror the LLVM lowering (backend/llvm/types.zig): the payload
                // area is the largest payload's bytes with a floor of 8, so it
                // never sizes to the tag alone.
                if (max_payload == 0) max_payload = 8;
                const tag_size = self.typeSizeBytes(e.tag_type);
                const tag_align = self.typeAlignBytes(e.tag_type);
                const raw = max_payload + tag_size;
                break :blk (raw + tag_align - 1) & ~(tag_align - 1);
            },
            // LLVM rounds arbitrary-width integers up to the next power-of-2
            // width before computing ABI size (i12 → 2 bytes, i24 → 4 bytes).
            .signed => |w| intAbiBytes(w),
            .unsigned => |w| intAbiBytes(w),
            else => 8,
        };
    }

    /// Compute the ABI alignment in bytes for a type, matching LLVM's rules.
    pub fn typeAlignBytes(self: *const TypeTable, ty: TypeId) usize {
        const ptr_align: usize = self.pointer_size;
        if (ty == .void) return 1;
        if (ty == .bool) return 1;
        if (ty == .u8 or ty == .i8) return 1;
        if (ty == .u16 or ty == .i16) return 2;
        if (ty == .i32 or ty == .u32 or ty == .f32) return 4;
        if (ty == .i64 or ty == .u64 or ty == .f64) return 8;
        if (ty == .usize or ty == .isize) return ptr_align;
        if (ty == .any) return 8; // {i64, i64} aligns to 8
        if (ty == .type_value) return 8; // 8-byte type handle
        if (ty.isBuiltin() and self.sliceInfoOf(ty) == null) return ptr_align;
        const info = self.get(ty);
        return switch (info) {
            .pointer, .many_pointer, .function => ptr_align,
            .slice => |s| @max(ptr_align, self.typeAlignBytes(s.len_type)),
            .closure => ptr_align, // {ptr, ptr}
            .optional => |o| blk: {
                const child_info = self.get(o.child);
                if (child_info == .pointer or child_info == .many_pointer or child_info == .function or child_info == .closure)
                    break :blk ptr_align;
                break :blk self.typeAlignBytes(o.child);
            },
            .@"struct" => |s| blk: {
                var max_a: usize = 1;
                for (s.fields) |f| {
                    const fa = self.typeAlignBytes(f.ty);
                    if (fa > max_a) max_a = fa;
                }
                break :blk max_a;
            },
            .@"union" => |u| if (self.unionLayout(u.fields)) |l| l.alignment else 1,
            .@"error" => 4, // the tag word; a payload area does not raise it
            // A stated layout IS the enum's shape, so its alignment is the
            // enum's — that is how an open set delivers its declared payload
            // alignment. Without one, the default `{tag, [N]u8}` shape aligns to
            // the tag word.
            .@"enum" => |e| blk: {
                if (e.layout) |lt| break :blk self.typeAlignBytes(lt);
                break :blk self.typeAlignBytes(e.tag_type);
            },
            .array => |a| self.typeAlignBytes(a.element),
            // LLVM gives vectors their NATURAL alignment — the ABI size
            // rounded up to a power of two — not the element alignment.
            // Element alignment here silently diverged from LLVM's struct
            // layout for any vector-typed field (wrong interior offsets;
            // total-size mismatches trip emit_llvm's verifySizes assert).
            .vector => |v| blk: {
                const raw = self.typeSizeBytes(v.element) * @as(usize, @intCast(v.length));
                break :blk std.math.ceilPowerOfTwo(usize, raw) catch raw;
            },
            .failable => |f| @max(self.typeAlignBytes(f.value), self.typeAlignBytes(f.err)),
            .signed => |w| intAbiBytes(w),
            .unsigned => |w| intAbiBytes(w),
            else => 8,
        };
    }

    /// Intern a string into the pool.
    pub fn internString(self: *TypeTable, str: []const u8) StringId {
        const id = self.strings.intern(self.alloc, str);
        if (self.va_list_name == null and std.mem.eql(u8, str, cvariadic_cursor)) self.va_list_name = id;
        return id;
    }

    /// Look up a string from its id.
    pub fn getString(self: *const TypeTable, id: StringId) []const u8 {
        return self.strings.get(id);
    }

    /// Format a TypeId for display (e.g., "i32", "*bool", "[]u8").
    pub fn typeName(self: *const TypeTable, id: TypeId) []const u8 {
        // Fast path for builtins
        return switch (id) {
            .void => "void",
            .bool => "bool",
            .i8 => "i8",
            .i16 => "i16",
            .i32 => "i32",
            .i64 => "i64",
            .u8 => "u8",
            .u16 => "u16",
            .u32 => "u32",
            .u64 => "u64",
            .f32 => "f32",
            .f64 => "f64",
            .string => "string",
            .string_z => "[:0]u8",
            .any => "any",
            .type_value => "Type",
            .noreturn => "noreturn",
            .isize => "isize",
            .usize => "usize",
            .unresolved => "<unresolved>",
            else => {
                // User types — format from TypeInfo
                const info = self.get(id);
                return switch (info) {
                    .@"struct" => |s| self.getString(s.name),
                    .@"enum" => |e| self.getString(e.name),
                    .@"union" => |u| self.getString(u.name),
                    .protocol => |p| self.getString(p.name),
                    .@"error" => |e| self.getString(e.name),
                    else => "?",
                };
            },
        };
    }

    /// The name a diagnostic sentence quotes for the channel `id`: its
    /// spelling, and — when another interned set renders under that same
    /// spelling — the file that declares this one, so a reader knows which
    /// declaration is meant. The qualified form is freshly allocated via
    /// `alloc`; every other answer is a borrowed slice.
    pub fn errorSetDiagnosticName(self: *const TypeTable, alloc: std.mem.Allocator, id: TypeId) []const u8 {
        if (id.isBuiltin()) return self.formatTypeName(alloc, id, null);
        const info = self.get(id);
        if (info != .@"error") return self.formatTypeName(alloc, id, null);
        const e = info.@"error";
        const name = self.getString(e.name);
        if (e.tags.len == 0 or !self.errorNameIsShared(e)) return name;
        const src = self.tags.ownerSource(self.tags.ownerOf(e.tags[0]));
        if (src == .empty) return name;
        return std.fmt.allocPrint(alloc, "{s} ({s})", .{ name, self.getString(src) }) catch name;
    }

    /// True when a second declaration renders under `e`'s spelling, so that
    /// spelling alone does not say which one is meant. A merge over part of one
    /// declaration's members renders under its spelling too, and is that same
    /// declaration — sharing is a difference of owner, not of member list.
    fn errorNameIsShared(self: *const TypeTable, e: TypeInfo.ErrorSetInfo) bool {
        const owner = self.tags.ownerOf(e.tags[0]);
        for (self.infos.items) |info| {
            if (info != .@"error") continue;
            const other = info.@"error";
            if (other.name != e.name or other.tags.len == 0) continue;
            if (self.tags.ownerOf(other.tags[0]) != owner) return true;
        }
        return false;
    }

    /// The channel `id` as a type writes it: `!Set`. A `|` spelling groups as
    /// `!(A | B)` so the bang binds the whole channel. The spelling of an open
    /// channel carries its own `!`.
    pub fn channelName(self: *const TypeTable, alloc: std.mem.Allocator, id: TypeId, leaf: ?Leaf) []const u8 {
        const name = self.formatTypeName(alloc, id, leaf);
        if (name.len > 0 and name[0] == '!') return name;
        if (std.mem.indexOfScalar(u8, name, '|') != null)
            return std.fmt.allocPrint(alloc, "!({s})", .{name}) catch "!";
        return std.fmt.allocPrint(alloc, "!{s}", .{name}) catch "!";
    }

    /// A caller's name for a nominal leaf — struct, enum, union, protocol,
    /// error set. Null keeps the declared spelling.
    pub const Leaf = struct {
        ctx: *anyopaque,
        name: *const fn (ctx: *anyopaque, id: TypeId) ?[]const u8,
    };

    /// Like `typeName` but produces structural names for compound
    /// types (`*T`, `[]T`, `[N]T`, `?T`, `@Vector(N,T)`, function types)
    /// instead of returning `"?"`, with every nominal leaf, at any depth,
    /// offered to `leaf` first. Compound names are freshly allocated via
    /// `alloc`; every builtin and named user type returns a borrowed slice.
    pub fn formatTypeName(self: *const TypeTable, alloc: std.mem.Allocator, id: TypeId, leaf: ?Leaf) []const u8 {
        if (id.isBuiltin()) return self.typeName(id);
        const info = self.get(id);
        return switch (info) {
            .@"struct", .@"enum", .@"union", .protocol, .@"error" => blk: {
                if (leaf) |l| if (l.name(l.ctx, id)) |n| break :blk n;
                break :blk self.typeName(id);
            },
            .pointer => |p| blk: {
                const inner = self.formatTypeName(alloc, p.pointee, leaf);
                break :blk std.fmt.allocPrint(alloc, "*{s}", .{inner}) catch "*?";
            },
            .many_pointer => |p| blk: {
                const inner = self.formatTypeName(alloc, p.element, leaf);
                if (p.sentinel) |x|
                    break :blk std.fmt.allocPrint(alloc, "[*:{d}]{s}", .{ x, inner }) catch "[*:?]?";
                break :blk std.fmt.allocPrint(alloc, "[*]{s}", .{inner}) catch "[*]?";
            },
            .slice => |s| blk: {
                const inner = self.formatTypeName(alloc, s.element, leaf);
                if (s.len_type == .i64) {
                    if (s.sentinel) |x|
                        break :blk std.fmt.allocPrint(alloc, "[:{d}]{s}", .{ x, inner }) catch "[:?]?";
                    break :blk std.fmt.allocPrint(alloc, "[]{s}", .{inner}) catch "[]?";
                }
                const len_name = self.formatTypeName(alloc, s.len_type, leaf);
                break :blk std.fmt.allocPrint(alloc, "@Slice({s},{s})", .{ inner, len_name }) catch "@Slice(?)";
            },
            .array => |a| blk: {
                const inner = self.formatTypeName(alloc, a.element, leaf);
                if (a.sentinel) |x|
                    break :blk std.fmt.allocPrint(alloc, "[{d}:{d}]{s}", .{ a.length, x, inner }) catch "[N:?]?";
                break :blk std.fmt.allocPrint(alloc, "[{d}]{s}", .{ a.length, inner }) catch "[N]?";
            },
            .vector => |v| blk: {
                const inner = self.formatTypeName(alloc, v.element, leaf);
                break :blk std.fmt.allocPrint(alloc, "@Vector({d},{s})", .{ v.length, inner }) catch "@Vector(?)";
            },
            .optional => |o| blk: {
                const inner = self.formatTypeName(alloc, o.child, leaf);
                break :blk std.fmt.allocPrint(alloc, "?{s}", .{inner}) catch "?_";
            },
            .function => |f| blk: {
                var buf = std.ArrayList(u8).empty;
                defer buf.deinit(alloc);
                buf.append(alloc, '(') catch break :blk "(?)";
                for (f.params, 0..) |p, i| {
                    if (i > 0) buf.appendSlice(alloc, ", ") catch break :blk "(?)";
                    buf.appendSlice(alloc, self.formatTypeName(alloc, p, leaf)) catch break :blk "(?)";
                }
                if (f.is_c_variadic) {
                    if (f.params.len > 0) buf.appendSlice(alloc, ", ") catch break :blk "(?)";
                    buf.appendSlice(alloc, "...") catch break :blk "(?)";
                }
                buf.append(alloc, ')') catch break :blk "(?)";
                if (f.ret != .void) {
                    buf.appendSlice(alloc, " -> ") catch break :blk "(?)";
                    buf.appendSlice(alloc, self.formatTypeName(alloc, f.ret, leaf)) catch break :blk "(?)";
                }
                buf.appendSlice(alloc, f.call_conv.typeSuffix()) catch break :blk "(?)";
                break :blk buf.toOwnedSlice(alloc) catch "(?)";
            },
            .closure => |co| blk: {
                if (co.init_target) |it| {
                    break :blk std.fmt.allocPrint(alloc, "@Init({s})", .{self.formatTypeName(alloc, it, leaf)}) catch "@Init(?)";
                }
                if (co.build_protocol) |bp| {
                    break :blk std.fmt.allocPrint(alloc, "@BuildBlock({s})", .{self.formatTypeName(alloc, bp, leaf)}) catch "@BuildBlock(?)";
                }
                var buf = std.ArrayList(u8).empty;
                defer buf.deinit(alloc);
                buf.appendSlice(alloc, "Closure(") catch break :blk "Closure(?)";
                for (co.params, 0..) |p, i| {
                    if (i > 0) buf.appendSlice(alloc, ", ") catch break :blk "Closure(?)";
                    buf.appendSlice(alloc, self.formatTypeName(alloc, p, leaf)) catch break :blk "Closure(?)";
                }
                buf.append(alloc, ')') catch break :blk "Closure(?)";
                if (co.ret != .void) {
                    buf.appendSlice(alloc, " -> ") catch break :blk "Closure(?)";
                    buf.appendSlice(alloc, self.formatTypeName(alloc, co.ret, leaf)) catch break :blk "Closure(?)";
                }
                break :blk buf.toOwnedSlice(alloc) catch "Closure(?)";
            },
            .failable => |f| blk: {
                var buf = std.ArrayList(u8).empty;
                defer buf.deinit(alloc);
                buf.append(alloc, '(') catch break :blk "(?)";
                const n = self.failableValueSlotCount(f);
                for (0..n) |i| {
                    if (i > 0) buf.appendSlice(alloc, ", ") catch break :blk "(?)";
                    buf.appendSlice(alloc, self.formatTypeName(alloc, self.failableValueSlotType(f, i), leaf)) catch break :blk "(?)";
                }
                if (n > 0) buf.appendSlice(alloc, ", ") catch break :blk "(?)";
                buf.appendSlice(alloc, self.channelName(alloc, f.err, leaf)) catch break :blk "(?)";
                buf.append(alloc, ')') catch break :blk "(?)";
                break :blk buf.toOwnedSlice(alloc) catch "(?)";
            },
            .pack => |pk| blk: {
                var buf = std.ArrayList(u8).empty;
                defer buf.deinit(alloc);
                buf.appendSlice(alloc, "pack(") catch break :blk "pack(?)";
                for (pk.elements, 0..) |e, i| {
                    if (i > 0) buf.appendSlice(alloc, ", ") catch break :blk "pack(?)";
                    buf.appendSlice(alloc, self.formatTypeName(alloc, e, leaf)) catch break :blk "pack(?)";
                }
                buf.append(alloc, ')') catch break :blk "pack(?)";
                break :blk buf.toOwnedSlice(alloc) catch "pack(?)";
            },
            .signed, .unsigned => std.fmt.allocPrint(alloc, "{f}", .{self.integerLayout(id).?}) catch "@int(?)",
            else => self.typeName(id),
        };
    }
};

// ── Intern map support ──────────────────────────────────────────────────
// We use a custom hash/eql context so structurally identical types dedup.

/// The name `TypeTable.findByName` answers for: a struct's, union's, enum's or
/// error set's.
fn indexedName(info: TypeInfo) ?StringId {
    return switch (info) {
        .@"struct" => |s| s.name,
        .@"union" => |u| u.name,
        .@"enum" => |e| e.name,
        .@"error" => |e| e.name,
        else => null,
    };
}

const TypeKey = struct {
    info: TypeInfo,
};

const TypeKeyContext = struct {
    pub fn hash(_: TypeKeyContext, key: TypeKey) u64 {
        var h = std.hash.Wyhash.init(0);
        hashTypeInfo(&h, key.info);
        return h.final();
    }

    pub fn eql(_: TypeKeyContext, a: TypeKey, b: TypeKey) bool {
        return typeInfoEql(a.info, b.info);
    }
};

fn hashTypeInfo(h: *std.hash.Wyhash, info: TypeInfo) void {
    // Hash the tag
    const tag: u8 = @intFromEnum(std.meta.activeTag(info));
    h.update(&.{tag});

    switch (info) {
        .signed => |w| h.update(&.{w}),
        .unsigned => |w| h.update(&.{w}),
        .f32, .f64, .void, .bool, .any, .type_value, .noreturn, .usize, .isize, .unresolved => {},
        .pointer => |p| h.update(std.mem.asBytes(&p.pointee)),
        .many_pointer => |p| {
            h.update(std.mem.asBytes(&p.element));
            hashSentinel(h, p.sentinel);
        },
        .slice => |s| {
            h.update(std.mem.asBytes(&s.element));
            h.update(std.mem.asBytes(&s.len_type));
            hashSentinel(h, s.sentinel);
        },
        .array => |a| {
            h.update(std.mem.asBytes(&a.element));
            h.update(std.mem.asBytes(&a.length));
            hashSentinel(h, a.sentinel);
        },
        .vector => |v| {
            h.update(std.mem.asBytes(&v.element));
            h.update(std.mem.asBytes(&v.length));
        },
        .optional => |o| h.update(std.mem.asBytes(&o.child)),
        .function => |f| {
            for (f.params) |p| h.update(std.mem.asBytes(&p));
            h.update(std.mem.asBytes(&f.ret));
            const cc_byte: u8 = @intFromEnum(f.call_conv);
            h.update(&.{cc_byte});
            const pack_present: u8 = if (f.pack_start != null) 1 else 0;
            h.update(&.{pack_present});
            if (f.pack_start) |ps| h.update(std.mem.asBytes(&ps));
            const tail_byte: u8 = if (f.is_c_variadic) 1 else 0;
            h.update(&.{tail_byte});
        },
        .closure => |c| {
            for (c.params) |p| h.update(std.mem.asBytes(&p));
            h.update(std.mem.asBytes(&c.ret));
            const pack_present: u8 = if (c.pack_start != null) 1 else 0;
            h.update(&.{pack_present});
            if (c.pack_start) |ps| h.update(std.mem.asBytes(&ps));
            if (c.init_target) |it| {
                h.update(std.mem.asBytes(&it));
                h.update(std.mem.asBytes(&c.init_site));
            }
            if (c.build_protocol) |bp| h.update(std.mem.asBytes(&bp));
        },
        // Nominal arms key by display name; `nominal_id` joins the key only when
        // nonzero, so structural interning hashes on the name alone.
        .@"struct" => |s| {
            h.update(std.mem.asBytes(&s.name));
            if (s.nominal_id != 0) h.update(std.mem.asBytes(&s.nominal_id));
        },
        .@"enum" => |e| {
            h.update(std.mem.asBytes(&e.name));
            if (e.nominal_id != 0) h.update(std.mem.asBytes(&e.nominal_id));
        },
        .@"union" => |u| {
            h.update(std.mem.asBytes(&u.name));
            if (u.nominal_id != 0) h.update(std.mem.asBytes(&u.nominal_id));
        },
        .protocol => |p| h.update(std.mem.asBytes(&p.name)),
        // An error channel keys by its MEMBER SET; the derived spelling is a
        // function of that set, and identifies a member-less channel alone.
        .@"error" => |e| {
            h.update(std.mem.asBytes(&e.name));
            for (e.tags) |t| h.update(std.mem.asBytes(&t));
        },
        .failable => |f| {
            h.update(std.mem.asBytes(&f.value));
            h.update(std.mem.asBytes(&f.err));
        },
        .pack => |p| {
            for (p.elements) |e| h.update(std.mem.asBytes(&e));
        },
    }
}

fn hashSentinel(h: *std.hash.Wyhash, sentinel: ?i64) void {
    const present: u8 = if (sentinel != null) 1 else 0;
    h.update(&.{present});
    if (sentinel) |v| h.update(std.mem.asBytes(&v));
}

fn sentinelEql(a: ?i64, b: ?i64) bool {
    if (a) |av| return if (b) |bv| av == bv else false;
    return b == null;
}

fn typeInfoEql(a: TypeInfo, b: TypeInfo) bool {
    const Tag = std.meta.Tag(TypeInfo);
    const a_tag: Tag = a;
    const b_tag: Tag = b;
    if (a_tag != b_tag) return false;

    return switch (a) {
        .signed => |w| w == b.signed,
        .unsigned => |w| w == b.unsigned,
        .f32, .f64, .void, .bool, .any, .type_value, .noreturn, .usize, .isize, .unresolved => true,
        .pointer => |p| p.pointee == b.pointer.pointee,
        .many_pointer => |p| p.element == b.many_pointer.element and sentinelEql(p.sentinel, b.many_pointer.sentinel),
        .slice => |s| s.element == b.slice.element and s.len_type == b.slice.len_type and sentinelEql(s.sentinel, b.slice.sentinel),
        .array => |ar| ar.element == b.array.element and ar.length == b.array.length and sentinelEql(ar.sentinel, b.array.sentinel),
        .vector => |v| v.element == b.vector.element and v.length == b.vector.length,
        .optional => |o| o.child == b.optional.child,
        .function => |f| {
            const g = b.function;
            if (f.params.len != g.params.len) return false;
            for (f.params, g.params) |fp, gp| {
                if (fp != gp) return false;
            }
            if (f.call_conv != g.call_conv) return false;
            if (f.is_c_variadic != g.is_c_variadic) return false;
            if ((f.pack_start == null) != (g.pack_start == null)) return false;
            if (f.pack_start) |fp| if (fp != g.pack_start.?) return false;
            return f.ret == g.ret;
        },
        .closure => |c| {
            const d = b.closure;
            if (c.params.len != d.params.len) return false;
            for (c.params, d.params) |cp, dp| {
                if (cp != dp) return false;
            }
            if ((c.pack_start == null) != (d.pack_start == null)) return false;
            if (c.pack_start) |cp| if (cp != d.pack_start.?) return false;
            if ((c.init_target == null) != (d.init_target == null)) return false;
            if (c.init_target) |ct| {
                if (ct != d.init_target.?) return false;
                if (c.init_site != d.init_site) return false;
            }
            if ((c.build_protocol == null) != (d.build_protocol == null)) return false;
            if (c.build_protocol) |cb| if (cb != d.build_protocol.?) return false;
            return c.ret == d.ret;
        },
        // Nominal arms compare display name + nominal id. With both ids 0 this is
        // name-only equality; a nonzero id distinguishes same-name authors.
        .@"struct" => |s| s.name == b.@"struct".name and s.nominal_id == b.@"struct".nominal_id,
        .@"enum" => |e| e.name == b.@"enum".name and e.nominal_id == b.@"enum".nominal_id,
        .@"union" => |u| u.name == b.@"union".name and u.nominal_id == b.@"union".nominal_id,
        .protocol => |p| p.name == b.protocol.name,
        .@"error" => |e| {
            const f = b.@"error";
            if (e.name != f.name or e.tags.len != f.tags.len) return false;
            for (e.tags, f.tags) |et, ft| {
                if (et != ft) return false;
            }
            return true;
        },
        .failable => |f| f.value == b.failable.value and f.err == b.failable.err,
        .pack => |p| {
            const q = b.pack;
            if (p.elements.len != q.elements.len) return false;
            for (p.elements, q.elements) |pe, qe| {
                if (pe != qe) return false;
            }
            return true;
        },
    };
}
