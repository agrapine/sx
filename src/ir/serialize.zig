const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const inst = @import("inst.zig");
const module_mod = @import("module.zig");
const reachability = @import("reachability.zig");
const comptime_vm = @import("comptime_vm.zig");
const comptime_value = @import("comptime_value.zig");

const TypeId = types.TypeId;
const TypeInfo = types.TypeInfo;
const TypeTable = types.TypeTable;
const StringId = types.StringId;
const Ref = inst.Ref;
const Op = inst.Op;
const ConstantValue = inst.ConstantValue;
const Module = module_mod.Module;

pub const magic = "SXIR";
pub const format_version: u32 = 1;

pub const TypeKind = enum(u8) {
    signed = 0,
    unsigned = 1,
    f32 = 2,
    f64 = 3,
    void = 4,
    bool = 5,
    @"struct" = 6,
    @"enum" = 7,
    @"union" = 8,
    array = 9,
    slice = 10,
    pointer = 11,
    many_pointer = 12,
    vector = 13,
    function = 14,
    closure = 15,
    optional = 16,
    failable = 17,
    pack = 18,
    any = 19,
    protocol = 20,
    @"error" = 21,
    noreturn = 22,
    usize = 23,
    isize = 24,
    type_value = 25,
    unresolved = 26,
};

pub const OptShape = enum(u8) {
    flag = 0,
    pointer_word = 1,
    high_bit = 2,
    slice = 3,
};

pub const CallConv = enum(u8) {
    default = 0,
    c = 1,
    win64 = 2,
};

pub const Linkage = enum(u8) {
    internal = 0,
    external = 1,
    private = 2,
};

pub const LayoutQuery = enum(u8) {
    size = 0,
    alignment = 1,
};

pub const ConformanceRow = enum(u8) {
    vtable = 0,
    bit = 1,
};

pub const AtomicOrdering = enum(u8) {
    relaxed = 0,
    acquire = 1,
    release = 2,
    acq_rel = 3,
    seq_cst = 4,
};

pub const AtomicRmwKind = enum(u8) {
    add = 0,
    sub = 1,
    bit_and = 2,
    bit_or = 3,
    bit_xor = 4,
    min = 5,
    max = 6,
    xchg = 7,
};

pub const AsmOperandRole = enum(u8) {
    out_value = 0,
    out_place = 1,
    input = 2,
};

pub const TypeCategory = enum(u8) {
    int = 0,
    signed = 1,
    unsigned = 2,
    @"struct" = 3,
    @"enum" = 4,
    @"union" = 5,
    slice = 6,
    array = 7,
    pointer = 8,
    vector = 9,
    optional = 10,
    @"error" = 11,
    closure = 12,
};

pub const Builtin = enum(u16) {
    math_sqrt = 0,
    math_abs = 1,
    math_floor = 2,
    math_ceil = 3,
    math_trunc = 4,
    math_round = 5,
    math_copysign = 6,
    math_fma = 7,
    math_sin = 8,
    math_cos = 9,
    math_tan = 10,
    math_asin = 11,
    math_acos = 12,
    math_atan = 13,
    math_atan2 = 14,
    math_exp = 15,
    math_exp2 = 16,
    math_log = 17,
    math_log2 = 18,
    math_log10 = 19,
    math_pow = 20,
    math_add_overflow = 21,
    math_sub_overflow = 22,
    math_mul_overflow = 23,
    math_saturating_add = 24,
    math_saturating_sub = 25,
    bit_leading_zeros = 26,
    bit_trailing_zeros = 27,
    bit_count_ones = 28,
    bit_byte_swap = 29,
    bit_reverse = 30,
    bit_rotate_left = 31,
    bit_rotate_right = 32,
    simd_mask = 33,
    simd_select = 34,
    simd_min = 35,
    simd_max = 36,
    simd_reduce_add = 37,
    simd_reduce_min = 38,
    simd_reduce_max = 39,
    trap = 40,
    mem_copy = 41,
    mem_move = 42,
    mem_set = 43,
    mem_cmp = 44,
    size_of = 45,
    align_of = 46,
    type_name = 47,
    is_unsigned = 48,
    read_integer = 49,
    rt_size_of = 50,
    rt_align_of = 51,
    rt_is_flags = 52,
    rt_member_count = 53,
    rt_variant_tag_type = 54,
    rt_slice_len_info = 55,
    rt_optional_probe = 56,
    rt_type_eq = 57,
    rt_member_type = 58,
    rt_field_offset = 59,
    type_info = 60,
};

pub const OpCode = enum(u8) {
    const_int = 0,
    const_float = 1,
    const_bool = 2,
    const_string = 3,
    const_null = 4,
    const_undef = 5,
    is_comptime = 6,
    interp_print_frames = 7,
    trace_frame = 8,
    trace_resolve = 9,
    const_type = 10,
    open_set_layout = 11,
    open_set_tag_of = 12,
    open_set_type_id = 13,
    conformance_lookup = 14,
    add = 15,
    sub = 16,
    mul = 17,
    div = 18,
    mod = 19,
    neg = 20,
    bit_and = 21,
    bit_or = 22,
    bit_xor = 23,
    bit_not = 24,
    shl = 25,
    shr = 26,
    cmp_eq = 27,
    cmp_ne = 28,
    cmp_lt = 29,
    cmp_le = 30,
    cmp_gt = 31,
    cmp_ge = 32,
    str_eq = 33,
    str_ne = 34,
    bool_and = 35,
    bool_or = 36,
    bool_not = 37,
    widen = 38,
    narrow = 39,
    bitcast = 40,
    int_to_float = 41,
    float_to_int = 42,
    alloca = 43,
    load = 44,
    store = 45,
    volatile_load = 46,
    volatile_store = 47,
    va_start = 48,
    va_arg = 49,
    va_copy = 50,
    va_end = 51,
    va_place = 52,
    va_pass = 53,
    atomic_load = 54,
    atomic_store = 55,
    atomic_rmw = 56,
    atomic_cmpxchg = 57,
    atomic_fence = 58,
    struct_init = 59,
    struct_get = 60,
    struct_gep = 61,
    enum_init = 62,
    enum_tag = 63,
    enum_payload = 64,
    union_get = 65,
    union_gep = 66,
    index_get = 67,
    index_gep = 68,
    length = 69,
    data_ptr = 70,
    subslice = 71,
    array_to_slice = 72,
    optional_wrap = 73,
    optional_unwrap = 74,
    optional_has_value = 75,
    optional_coalesce = 76,
    addr_of = 77,
    deref = 78,
    vec_splat = 79,
    vec_extract = 80,
    vec_insert = 81,
    call = 82,
    call_indirect = 83,
    call_closure = 84,
    call_builtin = 85,
    call_llvm_intrinsic = 86,
    cpu_has = 87,
    objc_msg_send = 88,
    jni_msg_send = 89,
    inline_asm = 90,
    closure_create = 91,
    global_get = 92,
    global_addr = 93,
    global_set = 94,
    func_ref = 95,
    block_param = 96,
    box_any = 97,
    unbox_any = 98,
    any_data = 99,
    make_any = 100,
    error_member_name_get = 101,
    error_name_get = 102,
    error_owner_get = 103,
    error_payload_view = 104,
    br = 105,
    cond_br = 106,
    switch_br = 107,
    ret = 108,
    ret_void = 109,
    @"unreachable" = 110,
    poison = 111,
    awaiting = 112,
};

pub const ConstTag = enum(u8) {
    int = 0,
    float = 1,
    boolean = 2,
    string = 3,
    null_val = 4,
    undef = 5,
    zeroinit = 6,
    aggregate = 7,
    vtable = 8,
    func_ref = 9,
    global_ref = 10,
};

fn wireOptShape(s: types.OptionalShape) OptShape {
    return switch (s) {
        .flag => .flag,
        .pointer_word => .pointer_word,
        .high_bit => .high_bit,
        .slice => .slice,
    };
}

fn wireCallConv(cc: TypeInfo.CallConv) CallConv {
    return switch (cc) {
        .default => .default,
        .c => .c,
        .win64 => .win64,
    };
}

fn wireLinkage(l: inst.Function.Linkage) Linkage {
    return switch (l) {
        .internal => .internal,
        .external => .external,
        .private => .private,
    };
}

fn wireLayoutQuery(q: inst.SetLayoutOf.Query) LayoutQuery {
    return switch (q) {
        .size => .size,
        .alignment => .alignment,
    };
}

fn wireConformanceRow(r: inst.ConformanceLookup.Row) ConformanceRow {
    return switch (r) {
        .vtable => .vtable,
        .bit => .bit,
    };
}

fn wireAtomicOrdering(o: inst.AtomicOrdering) AtomicOrdering {
    return switch (o) {
        .relaxed => .relaxed,
        .acquire => .acquire,
        .release => .release,
        .acqRel => .acq_rel,
        .seqCst => .seq_cst,
    };
}

fn wireAtomicRmwKind(k: inst.RmwKind) AtomicRmwKind {
    return switch (k) {
        .add => .add,
        .sub => .sub,
        .@"and" => .bit_and,
        .@"or" => .bit_or,
        .xor => .bit_xor,
        .min => .min,
        .max => .max,
        .xchg => .xchg,
    };
}

fn wireAsmOperandRole(r: inst.InlineAsm.AsmOperand.Role) AsmOperandRole {
    return switch (r) {
        .out_value => .out_value,
        .out_place => .out_place,
        .input => .input,
    };
}

fn wireTypeCategory(c: types.TypeCategory) TypeCategory {
    return switch (c) {
        .int => .int,
        .signed => .signed,
        .unsigned => .unsigned,
        .@"struct" => .@"struct",
        .@"enum" => .@"enum",
        .@"union" => .@"union",
        .slice => .slice,
        .array => .array,
        .pointer => .pointer,
        .vector => .vector,
        .optional => .optional,
        .@"error" => .@"error",
        .closure => .closure,
    };
}

fn wireBuiltin(b: inst.BuiltinId) Builtin {
    return switch (b) {
        .math_sqrt => .math_sqrt,
        .math_abs => .math_abs,
        .math_floor => .math_floor,
        .math_ceil => .math_ceil,
        .math_trunc => .math_trunc,
        .math_round => .math_round,
        .math_copysign => .math_copysign,
        .math_fma => .math_fma,
        .math_sin => .math_sin,
        .math_cos => .math_cos,
        .math_tan => .math_tan,
        .math_asin => .math_asin,
        .math_acos => .math_acos,
        .math_atan => .math_atan,
        .math_atan2 => .math_atan2,
        .math_exp => .math_exp,
        .math_exp2 => .math_exp2,
        .math_log => .math_log,
        .math_log2 => .math_log2,
        .math_log10 => .math_log10,
        .math_pow => .math_pow,
        .math_add_overflow => .math_add_overflow,
        .math_sub_overflow => .math_sub_overflow,
        .math_mul_overflow => .math_mul_overflow,
        .math_saturating_add => .math_saturating_add,
        .math_saturating_sub => .math_saturating_sub,
        .bit_leading_zeros => .bit_leading_zeros,
        .bit_trailing_zeros => .bit_trailing_zeros,
        .bit_count_ones => .bit_count_ones,
        .bit_byte_swap => .bit_byte_swap,
        .bit_reverse => .bit_reverse,
        .bit_rotate_left => .bit_rotate_left,
        .bit_rotate_right => .bit_rotate_right,
        .simd_mask => .simd_mask,
        .simd_select => .simd_select,
        .simd_min => .simd_min,
        .simd_max => .simd_max,
        .simd_reduce_add => .simd_reduce_add,
        .simd_reduce_min => .simd_reduce_min,
        .simd_reduce_max => .simd_reduce_max,
        .trap => .trap,
        .mem_copy => .mem_copy,
        .mem_move => .mem_move,
        .mem_set => .mem_set,
        .mem_cmp => .mem_cmp,
        .@"@sizeOf" => .size_of,
        .@"@alignOf" => .align_of,
        .type_name => .type_name,
        .is_unsigned => .is_unsigned,
        .read_integer => .read_integer,
        .@"rt_@sizeOf" => .rt_size_of,
        .@"rt_@alignOf" => .rt_align_of,
        .rt_is_flags => .rt_is_flags,
        .rt_member_count => .rt_member_count,
        .rt_variant_tag_type => .rt_variant_tag_type,
        .rt_slice_len_info => .rt_slice_len_info,
        .rt_optional_probe => .rt_optional_probe,
        .rt_type_eq => .rt_type_eq,
        .rt_member_type => .rt_member_type,
        .rt_field_offset => .rt_field_offset,
        .@"@typeInfo" => .type_info,
    };
}

const WireConst = union(enum) {
    int: i64,
    float: f64,
    boolean: bool,
    string: StringId,
    null_val,
    undef,
    zeroinit,
    aggregate: []const WireConst,
    vtable: []const ?inst.FuncId,
    func_ref: inst.FuncId,
    global_ref: struct { gid: u32, offset: u64 },
};

const SyntheticGlobal = struct {
    name: StringId,
    ty: TypeId,
    init_val: ?WireConst = null,
};

const Encoder = struct {
    alloc: Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn writeU8(self: *Encoder, v: u8) !void {
        try self.buf.append(self.alloc, v);
    }

    fn writeU16(self: *Encoder, v: u16) !void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .little);
        try self.buf.appendSlice(self.alloc, &b);
    }

    fn writeU32(self: *Encoder, v: u32) !void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try self.buf.appendSlice(self.alloc, &b);
    }

    fn writeU64(self: *Encoder, v: u64) !void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        try self.buf.appendSlice(self.alloc, &b);
    }

    fn writeI64(self: *Encoder, v: i64) !void {
        try self.writeU64(@bitCast(v));
    }

    fn writeBytes(self: *Encoder, bytes: []const u8) !void {
        try self.writeU32(@intCast(bytes.len));
        try self.buf.appendSlice(self.alloc, bytes);
    }

    fn writeRefs(self: *Encoder, refs: []const Ref) !void {
        try self.writeU32(@intCast(refs.len));
        for (refs) |r| try self.writeU32(r.index());
    }

    fn writeOptRef(self: *Encoder, r: Ref) !void {
        if (r != .none) {
            try self.writeU8(1);
            try self.writeU32(r.index());
        } else {
            try self.writeU8(0);
        }
    }

    fn writeOptType(self: *Encoder, ty: ?TypeId) !void {
        if (ty) |t| {
            try self.writeU8(1);
            try self.writeU32(t.index());
        } else {
            try self.writeU8(0);
        }
    }

    fn writeOptI64(self: *Encoder, v: ?i64) !void {
        if (v) |x| {
            try self.writeU8(1);
            try self.writeI64(x);
        } else {
            try self.writeU8(0);
        }
    }

    fn writeConst(self: *Encoder, tt: *const TypeTable, ty: TypeId, cv: WireConst) !void {
        switch (cv) {
            .int => |v| {
                try self.writeU8(@intFromEnum(ConstTag.int));
                try self.writeI64(v);
            },
            .float => |v| {
                try self.writeU8(@intFromEnum(ConstTag.float));
                if (tt.canonicalType(ty) == .f32) {
                    const f: f32 = @floatCast(v);
                    try self.writeU64(@as(u32, @bitCast(f)));
                } else {
                    try self.writeU64(@bitCast(v));
                }
            },
            .boolean => |v| {
                try self.writeU8(@intFromEnum(ConstTag.boolean));
                try self.writeU8(@intFromBool(v));
            },
            .string => |s| {
                try self.writeU8(@intFromEnum(ConstTag.string));
                try self.writeU32(s.index());
            },
            .null_val => try self.writeU8(@intFromEnum(ConstTag.null_val)),
            .undef => try self.writeU8(@intFromEnum(ConstTag.undef)),
            .zeroinit => try self.writeU8(@intFromEnum(ConstTag.zeroinit)),
            .aggregate => |elems| {
                try self.writeU8(@intFromEnum(ConstTag.aggregate));
                try self.writeU32(@intCast(elems.len));
                for (elems, 0..) |e, idx| {
                    const fty = aggregateElemType(tt, ty, elems, idx);
                    try self.writeConst(tt, fty, e);
                }
            },
            .vtable => |slots| {
                try self.writeU8(@intFromEnum(ConstTag.vtable));
                try self.writeU32(@intCast(slots.len));
                for (slots) |slot| {
                    if (slot) |fid| {
                        try self.writeU8(1);
                        try self.writeU32(fid.index());
                    } else {
                        try self.writeU8(0);
                    }
                }
            },
            .func_ref => |fid| {
                try self.writeU8(@intFromEnum(ConstTag.func_ref));
                try self.writeU32(fid.index());
            },
            .global_ref => |gr| {
                try self.writeU8(@intFromEnum(ConstTag.global_ref));
                try self.writeU32(gr.gid);
                try self.writeU64(gr.offset);
            },
        }
    }
};

fn aggregateElemType(tt: *const TypeTable, ty: TypeId, elems: []const WireConst, idx: usize) TypeId {
    const cty = tt.canonicalType(ty);
    return switch (tt.get(cty)) {
        .@"struct" => |s| if (idx < s.fields.len) s.fields[idx].ty else .i64,
        .array => |a| a.element,
        .vector => |v| v.element,
        .slice => |s| if (idx == 0) .usize else s.len_type,
        .optional => |o| if (tt.optionalShape(o.child) == .slice)
            (if (idx == 0) .usize else tt.lenTypeOf(o.child))
        else
            (if (idx == 0) o.child else .bool),
        .@"enum" => |e| blk: {
            if (idx == 0) break :blk e.tag_type;
            if (elems.len >= 1) switch (elems[0]) {
                .int => |tag_val| {
                    for (0..e.variants.len) |vi| {
                        if (tt.memberValue(cty, @intCast(vi)) == tag_val) {
                            break :blk e.variants[vi].payload;
                        }
                    }
                },
                else => {},
            };
            break :blk .i64;
        },
        .@"error" => blk: {
            if (idx == 0) break :blk .u32;
            if (elems.len >= 1) switch (elems[0]) {
                .int => |m| {
                    if (m >= 0 and @as(usize, @intCast(m)) < tt.tags.payloads.items.len) {
                        break :blk tt.memberPayload(@intCast(m));
                    }
                },
                else => {},
            };
            break :blk .i64;
        },
        .failable => |f| blk: {
            const n = tt.failableValueSlotCount(f);
            break :blk if (idx < n) tt.failableValueSlotType(f, idx) else f.err;
        },
        .@"union" => .u8,
        else => .i64,
    };
}

fn safeTypeSize(tt: *const TypeTable, id: TypeId) u32 {
    const info = tt.get(id);
    return switch (info) {
        .void, .noreturn, .pack, .unresolved => 0,
        else => @intCast(tt.typeSizeBytes(id)),
    };
}

fn safeTypeAlign(tt: *const TypeTable, id: TypeId) u32 {
    const info = tt.get(id);
    return switch (info) {
        .void, .noreturn, .pack, .unresolved => 1,
        else => @intCast(tt.typeAlignBytes(id)),
    };
}

fn encodeType(enc: *Encoder, tt: *const TypeTable, id: TypeId, display_name: StringId) !void {
    const info = tt.get(id);
    const kind: TypeKind = switch (info) {
        .signed => .signed,
        .unsigned => .unsigned,
        .f32 => .f32,
        .f64 => .f64,
        .void => .void,
        .bool => .bool,
        .@"struct" => .@"struct",
        .@"enum" => .@"enum",
        .@"union" => .@"union",
        .array => .array,
        .slice => .slice,
        .pointer => .pointer,
        .many_pointer => .many_pointer,
        .vector => .vector,
        .function => .function,
        .closure => .closure,
        .optional => .optional,
        .failable => .failable,
        .pack => .pack,
        .any => .any,
        .protocol => .protocol,
        .@"error" => .@"error",
        .noreturn => .noreturn,
        .usize => .usize,
        .isize => .isize,
        .type_value => .type_value,
        .unresolved => .unresolved,
    };
    try enc.writeU8(@intFromEnum(kind));
    try enc.writeU32(safeTypeSize(tt, id));
    try enc.writeU32(safeTypeAlign(tt, id));
    try enc.writeU32(display_name.index());
    try enc.writeU32(tt.canonicalType(id).index());

    switch (info) {
        .signed => |w| try enc.writeU8(w),
        .unsigned => |w| try enc.writeU8(w),
        .@"struct" => |s| {
            try enc.writeU32(s.name.index());
            var sflags: u8 = 0;
            if (s.is_protocol) sflags |= 1 << 0;
            if (tt.isAnonStruct(id)) sflags |= 1 << 1;
            try enc.writeU8(sflags);
            try enc.writeU32(@intCast(s.fields.len));
            for (s.fields, 0..) |f, fi| {
                const off = tt.memberOffsetBytes(id, @intCast(fi)).?;
                try enc.writeU32(f.name.index());
                try enc.writeU32(f.ty.index());
                try enc.writeU32(@intCast(off));
            }
        },
        .@"enum" => |e| {
            try enc.writeU32(e.name.index());
            try enc.writeU32(e.tag_type.index());
            const has_payload = e.hasPayload();
            var eflags: u8 = 0;
            if (has_payload) eflags |= 1 << 0;
            if (e.is_flags) eflags |= 1 << 1;
            try enc.writeU8(eflags);
            const payload_off: u32 = if (has_payload) @intCast(tt.payloadOffset(e)) else 0;
            try enc.writeU32(payload_off);
            try enc.writeU32(@intCast(e.variants.len));
            for (e.variants, 0..) |v, vi| {
                try enc.writeU32(v.name.index());
                try enc.writeU32(v.payload.index());
                const tag_val: i64 = if (e.values) |vals| vals[vi] else @intCast(vi);
                try enc.writeI64(tag_val);
            }
        },
        .@"union" => |u| {
            try enc.writeU32(u.name.index());
            try enc.writeU32(@intCast(u.fields.len));
            for (u.fields) |f| {
                try enc.writeU32(f.name.index());
                try enc.writeU32(f.ty.index());
            }
        },
        .array => |a| {
            try enc.writeU32(a.element.index());
            try enc.writeU32(a.length);
            try enc.writeU32(a.storageLen());
            try enc.writeOptI64(a.sentinel);
        },
        .slice => |s| {
            try enc.writeU32(s.element.index());
            try enc.writeU32(s.len_type.index());
            try enc.writeU32(@intCast(tt.fatLenField(s.len_type).offset));
            try enc.writeOptI64(s.sentinel);
        },
        .pointer => |p| try enc.writeU32(p.pointee.index()),
        .many_pointer => |m| {
            try enc.writeU32(m.element.index());
            try enc.writeOptI64(m.sentinel);
        },
        .vector => |v| {
            try enc.writeU32(v.element.index());
            try enc.writeU32(v.length);
        },
        .optional => |o| {
            const shape = tt.optionalShape(o.child);
            const child_sz = safeTypeSize(tt, o.child);
            try enc.writeU32(o.child.index());
            try enc.writeU8(@intFromEnum(wireOptShape(shape)));
            try enc.writeU32(if (shape == .flag) child_sz else 0);
            try enc.writeI64(tt.optionalProbe(id).?);
        },
        .failable => |f| {
            try enc.writeU32(f.value.index());
            try enc.writeU32(f.err.index());
            try enc.writeU32(@intCast(tt.failableErrorOffset(f)));
        },
        .function => |fn_info| {
            try enc.writeU32(fn_info.ret.index());
            try enc.writeU8(@intFromEnum(wireCallConv(fn_info.call_conv)));
            try enc.writeU8(@intFromBool(fn_info.is_c_variadic));
            try enc.writeU32(@intCast(fn_info.params.len));
            for (fn_info.params) |p| try enc.writeU32(p.index());
        },
        .closure => |cl| {
            try enc.writeU32(cl.ret.index());
            try enc.writeU32(@intCast(cl.params.len));
            for (cl.params) |p| try enc.writeU32(p.index());
        },
        .@"error" => |es| {
            try enc.writeU32(@intCast(es.tags.len));
            for (es.tags) |tag| try enc.writeU32(tag);
        },
        .f32, .f64, .void, .bool, .pack, .any, .protocol, .noreturn, .usize, .isize, .type_value, .unresolved => {},
    }
}

fn encodeInst(enc: *Encoder, tt: *const TypeTable, ins: inst.Inst) !void {
    const code: OpCode = switch (ins.op) {
        .const_int => .const_int,
        .const_float => .const_float,
        .const_bool => .const_bool,
        .const_string => .const_string,
        .const_null => .const_null,
        .const_undef => .const_undef,
        .is_comptime => .is_comptime,
        .interp_print_frames => .interp_print_frames,
        .trace_frame => .trace_frame,
        .trace_resolve => .trace_resolve,
        .const_type => .const_type,
        .open_set_layout => .open_set_layout,
        .open_set_tag_of => .open_set_tag_of,
        .open_set_type_id => .open_set_type_id,
        .conformance_lookup => .conformance_lookup,
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .neg => .neg,
        .bit_and => .bit_and,
        .bit_or => .bit_or,
        .bit_xor => .bit_xor,
        .bit_not => .bit_not,
        .shl => .shl,
        .shr => .shr,
        .cmp_eq => .cmp_eq,
        .cmp_ne => .cmp_ne,
        .cmp_lt => .cmp_lt,
        .cmp_le => .cmp_le,
        .cmp_gt => .cmp_gt,
        .cmp_ge => .cmp_ge,
        .str_eq => .str_eq,
        .str_ne => .str_ne,
        .bool_and => .bool_and,
        .bool_or => .bool_or,
        .bool_not => .bool_not,
        .widen => .widen,
        .narrow => .narrow,
        .bitcast => .bitcast,
        .int_to_float => .int_to_float,
        .float_to_int => .float_to_int,
        .alloca => .alloca,
        .load => .load,
        .store => .store,
        .volatile_load => .volatile_load,
        .volatile_store => .volatile_store,
        .va_start => .va_start,
        .va_arg => .va_arg,
        .va_copy => .va_copy,
        .va_end => .va_end,
        .va_place => .va_place,
        .va_pass => .va_pass,
        .atomic_load => .atomic_load,
        .atomic_store => .atomic_store,
        .atomic_rmw => .atomic_rmw,
        .atomic_cmpxchg => .atomic_cmpxchg,
        .atomic_fence => .atomic_fence,
        .struct_init => .struct_init,
        .struct_get => .struct_get,
        .struct_gep => .struct_gep,
        .enum_init => .enum_init,
        .enum_tag => .enum_tag,
        .enum_payload => .enum_payload,
        .union_get => .union_get,
        .union_gep => .union_gep,
        .index_get => .index_get,
        .index_gep => .index_gep,
        .length => .length,
        .data_ptr => .data_ptr,
        .subslice => .subslice,
        .array_to_slice => .array_to_slice,
        .optional_wrap => .optional_wrap,
        .optional_unwrap => .optional_unwrap,
        .optional_has_value => .optional_has_value,
        .optional_coalesce => .optional_coalesce,
        .addr_of => .addr_of,
        .deref => .deref,
        .vec_splat => .vec_splat,
        .vec_extract => .vec_extract,
        .vec_insert => .vec_insert,
        .call => .call,
        .call_indirect => .call_indirect,
        .call_closure => .call_closure,
        .call_builtin => .call_builtin,
        .call_llvm_intrinsic => .call_llvm_intrinsic,
        .cpu_has => .cpu_has,
        .objc_msg_send => .objc_msg_send,
        .jni_msg_send => .jni_msg_send,
        .inline_asm => .inline_asm,
        .closure_create => .closure_create,
        .global_get => .global_get,
        .global_addr => .global_addr,
        .global_set => .global_set,
        .func_ref => .func_ref,
        .block_param => .block_param,
        .box_any => .box_any,
        .unbox_any => .unbox_any,
        .any_data => .any_data,
        .make_any => .make_any,
        .error_member_name_get => .error_member_name_get,
        .error_name_get => .error_name_get,
        .error_owner_get => .error_owner_get,
        .error_payload_view => .error_payload_view,
        .br => .br,
        .cond_br => .cond_br,
        .switch_br => .switch_br,
        .ret => .ret,
        .ret_void => .ret_void,
        .@"unreachable" => .@"unreachable",
        .poison => .poison,
        .awaiting => .awaiting,
    };
    try enc.writeU8(@intFromEnum(code));
    try enc.writeU32(ins.ty.index());
    try enc.writeU32(ins.span.start);
    try enc.writeU32(ins.span.end);

    switch (ins.op) {
        .const_int => |v| try enc.writeI64(v),
        .const_float => |v| {
            if (tt.canonicalType(ins.ty) == .f32) {
                const f: f32 = @floatCast(v);
                try enc.writeU64(@as(u32, @bitCast(f)));
            } else {
                try enc.writeU64(@bitCast(v));
            }
        },
        .const_bool => |v| try enc.writeU8(@intFromBool(v)),
        .const_string => |s| try enc.writeU32(s.index()),
        .const_null, .const_undef, .is_comptime, .interp_print_frames, .trace_frame, .ret_void, .@"unreachable", .poison, .awaiting => {},
        .const_type => |t| try enc.writeU32(t.index()),
        .open_set_layout => |x| {
            try enc.writeU32(x.measured.index());
            try enc.writeU8(@intFromEnum(wireLayoutQuery(x.query)));
        },
        .open_set_tag_of => |x| {
            try enc.writeU32(x.set.index());
            try enc.writeU32(x.member.index());
        },
        .open_set_type_id => |x| {
            try enc.writeU32(x.set.index());
            try enc.writeU32(x.tag.index());
            try enc.writeU32(x.table.index());
        },
        .conformance_lookup => |x| {
            try enc.writeU32(x.contract.index());
            try enc.writeU32(x.tag.index());
            try enc.writeU32(x.table.index());
            try enc.writeU8(@intFromEnum(wireConformanceRow(x.row)));
        },
        .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .shl, .shr, .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge, .bool_and, .bool_or, .index_get, .index_gep, .optional_coalesce, .vec_extract => |b| {
            try enc.writeU32(b.lhs.index());
            try enc.writeU32(b.rhs.index());
        },
        .str_eq, .str_ne => |s| {
            try enc.writeU32(s.lhs.index());
            try enc.writeU32(s.rhs.index());
            try enc.writeU32(s.elem_size);
        },
        .neg, .bit_not, .bool_not, .load, .volatile_load, .trace_resolve, .va_start, .va_arg, .va_end, .va_place, .va_pass, .enum_tag, .length, .data_ptr, .array_to_slice, .optional_wrap, .optional_unwrap, .optional_has_value, .addr_of, .deref, .vec_splat, .unbox_any, .any_data, .error_member_name_get, .error_name_get, .error_owner_get, .error_payload_view, .ret => |u| {
            try enc.writeU32(u.operand.index());
        },
        .widen, .narrow, .bitcast, .int_to_float, .float_to_int => |c| {
            try enc.writeU32(c.operand.index());
            try enc.writeU32(c.from.index());
            try enc.writeU32(c.to.index());
        },
        .alloca => |a| {
            try enc.writeU32(a.ty.index());
            try enc.writeU32(@intCast(a.alignment));
        },
        .store, .volatile_store => |s| {
            try enc.writeU32(s.ptr.index());
            try enc.writeU32(s.val.index());
            try enc.writeOptType(if (s.val_ty == .void) null else s.val_ty);
        },
        .va_copy => |v| {
            try enc.writeU32(v.dst.index());
            try enc.writeU32(v.src.index());
        },
        .atomic_load => |a| {
            try enc.writeU32(a.ptr.index());
            try enc.writeU8(@intFromEnum(wireAtomicOrdering(a.ordering)));
        },
        .atomic_store => |a| {
            try enc.writeU32(a.ptr.index());
            try enc.writeU32(a.val.index());
            try enc.writeOptType(if (a.val_ty == .void) null else a.val_ty);
            try enc.writeU8(@intFromEnum(wireAtomicOrdering(a.ordering)));
        },
        .atomic_rmw => |a| {
            try enc.writeU32(a.ptr.index());
            try enc.writeU32(a.operand.index());
            try enc.writeOptType(if (a.val_ty == .void) null else a.val_ty);
            try enc.writeU8(@intFromEnum(wireAtomicOrdering(a.ordering)));
            try enc.writeU8(@intFromEnum(wireAtomicRmwKind(a.kind)));
        },
        .atomic_cmpxchg => |a| {
            try enc.writeU32(a.ptr.index());
            try enc.writeU32(a.cmp.index());
            try enc.writeU32(a.new.index());
            try enc.writeOptType(if (a.val_ty == .void) null else a.val_ty);
            try enc.writeU8(@intFromEnum(wireAtomicOrdering(a.success_ordering)));
            try enc.writeU8(@intFromEnum(wireAtomicOrdering(a.failure_ordering)));
            try enc.writeU8(@intFromBool(a.weak));
        },
        .atomic_fence => |a| try enc.writeU8(@intFromEnum(wireAtomicOrdering(a.ordering))),
        .struct_init => |agg| try enc.writeRefs(agg.fields),
        .struct_get, .struct_gep, .enum_payload, .union_get, .union_gep => |fa| {
            try enc.writeU32(fa.base.index());
            try enc.writeU32(fa.field_index);
            try enc.writeOptType(fa.base_type);
        },
        .enum_init => |ei| {
            try enc.writeI64(ei.tag);
            try enc.writeOptRef(ei.payload);
        },
        .subslice => |ss| {
            try enc.writeU32(ss.base.index());
            try enc.writeU32(ss.lo.index());
            try enc.writeU32(ss.hi.index());
            try enc.writeU32(ss.base_ty.index());
        },
        .vec_insert => |t| {
            try enc.writeU32(t.a.index());
            try enc.writeU32(t.b.index());
            try enc.writeU32(t.c.index());
        },
        .call => |call| {
            try enc.writeU32(call.callee.index());
            try enc.writeRefs(call.args);
        },
        .call_indirect, .call_closure => |ci| {
            try enc.writeU32(ci.callee.index());
            try enc.writeRefs(ci.args);
        },
        .call_builtin => |cb| {
            try enc.writeU16(@intFromEnum(wireBuiltin(cb.builtin)));
            try enc.writeRefs(cb.args);
        },
        .call_llvm_intrinsic => |cl| {
            try enc.writeU32(cl.callee.index());
            try enc.writeRefs(cl.args);
        },
        .cpu_has => |ch| {
            try enc.writeU32(@intCast(ch.features.len));
            for (ch.features) |f| try enc.writeU16(f);
        },
        .objc_msg_send => |o| {
            try enc.writeU32(o.recv.index());
            try enc.writeU32(o.sel.index());
            try enc.writeRefs(o.args);
        },
        .jni_msg_send => |j| {
            try enc.writeU32(j.env.index());
            try enc.writeU32(j.name.index());
            try enc.writeU32(j.sig.index());
            try enc.writeRefs(j.args);
        },
        .inline_asm => |ia| {
            try enc.writeU32(ia.template.index());
            try enc.writeU8(@intFromBool(ia.has_side_effects));
            try enc.writeU32(@intCast(ia.operands.len));
            for (ia.operands) |opnd| {
                try enc.writeU8(@intFromEnum(wireAsmOperandRole(opnd.role)));
                try enc.writeU32(opnd.name.index());
                try enc.writeU32(opnd.constraint.index());
                try enc.writeOptRef(opnd.operand);
                try enc.writeU32(opnd.out_ty.index());
            }
            try enc.writeU32(@intCast(ia.clobbers.len));
            for (ia.clobbers) |cl| try enc.writeU32(cl.index());
        },
        .closure_create => |cc| {
            try enc.writeU32(cc.func.index());
            try enc.writeOptRef(cc.env);
        },
        .global_get, .global_addr => |gid| try enc.writeU32(gid.index()),
        .global_set => |gs| {
            try enc.writeU32(gs.global.index());
            try enc.writeU32(gs.value.index());
        },
        .func_ref => |fid| try enc.writeU32(fid.index()),
        .block_param => |bp| {
            try enc.writeU32(bp.block.index());
            try enc.writeU32(bp.param_index);
        },
        .box_any => |ba| {
            try enc.writeU32(ba.operand.index());
            try enc.writeU32(ba.source_type.index());
        },
        .make_any => |ma| {
            try enc.writeU32(ma.tag.index());
            try enc.writeU32(ma.data.index());
        },
        .br => |b| {
            try enc.writeU32(b.target.index());
            try enc.writeRefs(b.args);
        },
        .cond_br => |cb| {
            try enc.writeU32(cb.cond.index());
            try enc.writeU32(cb.then_target.index());
            try enc.writeRefs(cb.then_args);
            try enc.writeU32(cb.else_target.index());
            try enc.writeRefs(cb.else_args);
        },
        .switch_br => |sb| {
            try enc.writeU32(sb.operand.index());
            try enc.writeU32(sb.default.index());
            try enc.writeRefs(sb.default_args);
            try enc.writeU32(@intCast(sb.cases.len));
            for (sb.cases) |c| {
                try enc.writeI64(c.value);
                try enc.writeU32(c.target.index());
                try enc.writeRefs(c.args);
            }
            try enc.writeU32(@intCast(sb.category_cases.len));
            for (sb.category_cases) |cc| {
                try enc.writeU8(@intFromEnum(wireTypeCategory(cc.category)));
                try enc.writeU32(cc.target.index());
            }
        },
    }
}

fn aggregateValueElemType(tt: *const TypeTable, ty: TypeId, elems: []const comptime_value.Value, idx: usize) TypeId {
    const cty = tt.canonicalType(ty);
    return switch (tt.get(cty)) {
        .@"struct" => |s| if (idx < s.fields.len) s.fields[idx].ty else .i64,
        .array => |a| a.element,
        .vector => |v| v.element,
        .slice => |s| if (idx == 0) .usize else s.len_type,
        .optional => |o| if (tt.optionalShape(o.child) == .slice)
            (if (idx == 0) .usize else tt.lenTypeOf(o.child))
        else
            (if (idx == 0) o.child else .bool),
        .@"enum" => |e| blk: {
            if (idx == 0) break :blk e.tag_type;
            if (elems.len >= 1) if (elems[0].asInt()) |tag_val| {
                for (0..e.variants.len) |vi| {
                    if (tt.memberValue(cty, @intCast(vi)) == tag_val) {
                        break :blk e.variants[vi].payload;
                    }
                }
            };
            break :blk .i64;
        },
        .@"error" => blk: {
            if (idx == 0) break :blk .u32;
            if (elems.len >= 1) if (elems[0].asInt()) |m| {
                if (m >= 0 and @as(usize, @intCast(m)) < tt.tags.payloads.items.len) {
                    break :blk tt.memberPayload(@intCast(m));
                }
            };
            break :blk .i64;
        },
        .failable => |f| blk: {
            const n = tt.failableValueSlotCount(f);
            break :blk if (idx < n) tt.failableValueSlotType(f, idx) else f.err;
        },
        .@"union" => .u8,
        else => .i64,
    };
}

fn readHostBytes(addr: usize, len: usize) ?[]const u8 {
    if (addr == 0) return if (len == 0) &.{} else null;
    const ptr: [*]const u8 = @ptrFromInt(addr);
    return ptr[0..len];
}

const ConstLowerer = struct {
    alloc: Allocator,
    mod: *Module,
    extra_globals: std.ArrayList(SyntheticGlobal) = .empty,
    object_globals: std.AutoHashMap(usize, u32),

    fn fromConstVal(self: *ConstLowerer, cv: ConstantValue) !WireConst {
        return switch (cv) {
            .int => |v| .{ .int = v },
            .float => |v| .{ .float = v },
            .boolean => |v| .{ .boolean = v },
            .string => |s| .{ .string = s },
            .null_val => .null_val,
            .undef => .undef,
            .zeroinit => .zeroinit,
            .vtable => |slots| .{ .vtable = slots },
            .func_ref => |fid| .{ .func_ref = fid },
            .global_ref => |gid| .{ .global_ref = .{ .gid = gid.index(), .offset = 0 } },
            .aggregate => |elems| blk: {
                const out = try self.alloc.alloc(WireConst, elems.len);
                for (elems, 0..) |e, i| out[i] = try self.fromConstVal(e);
                break :blk .{ .aggregate = out };
            },
        };
    }

    fn fromImageRef(self: *ConstLowerer, ref: comptime_value.Value.ImageRef, global_name: []const u8) anyerror!WireConst {
        return switch (ref) {
            .global => |gid| .{ .global_ref = .{ .gid = gid.index(), .offset = 0 } },
            .member => |m| blk: {
                const off = m.offsetIn(&self.mod.types, self.mod.globals.items[m.global.index()].ty);
                break :blk .{ .global_ref = .{ .gid = m.global.index(), .offset = @intCast(off) } };
            },
            .object => |obj| blk: {
                const key = @intFromPtr(obj);
                if (self.object_globals.get(key)) |gid| {
                    break :blk .{ .global_ref = .{ .gid = gid, .offset = 0 } };
                }
                const extra_idx = self.extra_globals.items.len;
                const gid: u32 = @intCast(self.mod.globals.items.len + extra_idx);
                var name_buf: [64]u8 = undefined;
                const name_slice = std.fmt.bufPrint(&name_buf, "__sx_ct_obj.{d}", .{extra_idx}) catch "__sx_ct_obj";
                const name_owned = try self.alloc.dupe(u8, name_slice);
                const name_id = self.mod.types.internString(name_owned);
                try self.extra_globals.append(self.alloc, .{
                    .name = name_id,
                    .ty = obj.ty,
                    .init_val = null,
                });
                try self.object_globals.put(key, gid);
                const init_wc = try self.fromValue(obj.value, obj.ty, global_name);
                self.extra_globals.items[extra_idx].init_val = init_wc;
                break :blk .{ .global_ref = .{ .gid = gid, .offset = 0 } };
            },
        };
    }

    fn fromValue(self: *ConstLowerer, v: comptime_value.Value, ty: TypeId, global_name: []const u8) anyerror!WireConst {
        return switch (v) {
            .int => |x| .{ .int = x },
            .float => |x| .{ .float = x },
            .boolean => |x| .{ .boolean = x },
            .string => |s| .{ .string = self.mod.types.internString(s) },
            .null_val => .null_val,
            .undef, .void_val => .undef,
            .func_ref => |fid| .{ .func_ref = fid },
            .type_tag => |tid| .{ .int = @intCast(tid.index()) },
            .image_ref => |ref| try self.fromImageRef(ref, global_name),
            .aggregate => |elems| blk: {
                const tt = &self.mod.types;
                const cty = tt.canonicalType(ty);
                const info = tt.get(cty);
                const is_slice = info == .slice or (info == .optional and tt.optionalShape(info.optional.child) == .slice);
                if (is_slice and elems.len == 2) {
                    const data = elems[0];
                    const len_i = elems[1].asInt() orelse {
                        std.debug.print(
                            "error: comptime init of '{s}' produced a slice whose length is not an integer\n",
                            .{global_name},
                        );
                        return error.ComptimeInitFailed;
                    };
                    if (data == .image_ref) {
                        const out = try self.alloc.alloc(WireConst, 2);
                        out[0] = try self.fromImageRef(data.image_ref, global_name);
                        out[1] = .{ .int = len_i };
                        break :blk .{ .aggregate = out };
                    }
                    const len: usize = @intCast(len_i);
                    const bytes_opt: ?[]const u8 = switch (data) {
                        .byte_ptr => |addr| readHostBytes(addr, len),
                        .int => |iv| if (iv == 0 and len == 0) &.{} else if (iv == 0) null else readHostBytes(@as(usize, @bitCast(iv)), len),
                        .string => |s| if (len <= s.len) s[0..len] else null,
                        else => null,
                    };
                    const bytes = bytes_opt orelse {
                        std.debug.print(
                            "error: comptime init of '{s}' produced a slice whose data ({s}) cannot be serialized\n",
                            .{ global_name, @tagName(data) },
                        );
                        return error.ComptimeInitFailed;
                    };
                    const owned = try self.alloc.dupe(u8, bytes);
                    break :blk .{ .string = self.mod.types.internString(owned) };
                }
                const out = try self.alloc.alloc(WireConst, elems.len);
                for (elems, 0..) |e, i| {
                    const fty = aggregateValueElemType(tt, ty, elems, i);
                    out[i] = try self.fromValue(e, fty, global_name);
                }
                break :blk .{ .aggregate = out };
            },
            .heap_ptr, .byte_ptr, .slot_ptr, .closure => {
                std.debug.print(
                    "error: comptime init of '{s}' produced a {s} value, which cannot be serialized as a static constant\n",
                    .{ global_name, @tagName(v) },
                );
                return error.ComptimeInitFailed;
            },
        };
    }
};

fn comptimeErrChannel(tt: *const TypeTable, ty: TypeId) ?TypeId {
    if (ty.isBuiltin()) return null;
    return switch (tt.get(ty)) {
        .@"error" => ty,
        .failable => |f| f.err,
        else => null,
    };
}

fn escapedMember(channel: comptime_value.Value) u32 {
    return switch (channel) {
        .int => |v| @truncate(@as(u64, @bitCast(v))),
        .aggregate => |parts| if (parts.len > 0) escapedMember(parts[0]) else 0,
        else => 0,
    };
}

fn unwrapComptimeFailable(mod: *const Module, result: comptime_value.Value, fail_ty: TypeId, gname: []const u8) !comptime_value.Value {
    const channel = comptimeErrChannel(&mod.types, fail_ty) orelse return result;
    var tag: u32 = 0;
    var success: comptime_value.Value = .void_val;
    if (channel == fail_ty) {
        tag = escapedMember(result);
    } else {
        const fields = switch (result) {
            .aggregate => |f| f,
            else => return result,
        };
        if (fields.len == 0) return result;
        tag = escapedMember(fields[fields.len - 1]);
        success = if (fields.len == 2) fields[0] else .{ .aggregate = fields[0 .. fields.len - 1] };
    }
    if (tag == 0) return success;
    const tname = mod.types.tags.getName(tag);
    std.debug.print("error: comptime `@run` ({s}) raised an unhandled error: {s}\n", .{ gname, tname });
    return error.ComptimeInitFailed;
}

/// Encodes `mod` into a deterministic SXIR v1 byte stream. Only runtime-reachable
/// function bodies are serialized; unreachable functions keep their header slots so
/// FuncId indices stay dense and unchanged.
pub fn encodeModule(alloc: Allocator, mod: *Module) ![]u8 {
    // Evaluate comptime global initializers and intern display/error-tag names
    // before string pool emission so all strings enter the pool first.
    var eval_arena = std.heap.ArenaAllocator.init(alloc);
    defer eval_arena.deinit();
    const scratch = eval_arena.allocator();

    var lowerer = ConstLowerer{
        .alloc = scratch,
        .mod = mod,
        .object_globals = std.AutoHashMap(usize, u32).init(scratch),
    };

    const eval_inits = try scratch.alloc(?WireConst, mod.globals.items.len);
    for (mod.globals.items, 0..) |g, gi| {
        var init_val: ?WireConst = if (g.init_val) |iv| try lowerer.fromConstVal(iv) else null;
        if (g.comptime_func) |fid| {
            const ev = comptime_vm.tryEval(alloc, mod, fid, &mod.build_config, null, null, .{});
            defer ev.destroy();
            const gname = mod.types.getString(g.name);
            const raw_val = ev.completed() orelse {
                std.debug.print("error: comptime init of '{s}' failed: {s}\n", .{ gname, comptime_vm.last_bail_reason orelse "<unknown>" });
                return error.ComptimeInitFailed;
            };
            const cf_ret = mod.getFunction(fid).ret;
            const val = try unwrapComptimeFailable(mod, raw_val, cf_ret, gname);
            if (g.ty != .void) {
                init_val = try lowerer.fromValue(val, g.ty, gname);
            }
        }
        eval_inits[gi] = init_val;
    }

    const type_count = mod.types.infos.items.len;
    const type_names = try scratch.alloc(StringId, type_count);
    for (0..type_count) |ti| {
        const raw_name = mod.types.formatTypeName(scratch, TypeId.fromIndex(@intCast(ti)), null);
        const owned = try scratch.dupe(u8, raw_name);
        type_names[ti] = mod.types.internString(owned);
    }

    const tag_count = mod.types.tags.names.items.len;
    const tag_member_names = try scratch.alloc(StringId, tag_count);
    const tag_qual_names = try scratch.alloc(StringId, tag_count);
    for (0..tag_count) |ti| {
        const mname = try scratch.dupe(u8, mod.types.tags.names.items[ti]);
        tag_member_names[ti] = mod.types.internString(mname);
        const qname = mod.types.memberQualifiedName(scratch, @intCast(ti));
        tag_qual_names[ti] = mod.types.internString(qname);
    }

    var enc = Encoder{ .alloc = alloc };
    errdefer enc.buf.deinit(alloc);

    try enc.buf.appendSlice(alloc, magic);
    try enc.writeU32(format_version);
    try enc.writeU8(mod.types.pointer_size);
    try enc.writeU8(@intFromBool(mod.has_implicit_ctx));
    try enc.writeU16(0);

    // String pool
    const strings = mod.types.strings.strings.items;
    try enc.writeU32(@intCast(strings.len));
    for (strings) |s| try enc.writeBytes(s);

    // Type table
    try enc.writeU32(@intCast(type_count));
    for (0..type_count) |ti| {
        try encodeType(&enc, &mod.types, TypeId.fromIndex(@intCast(ti)), type_names[ti]);
    }

    // Error tag table
    try enc.writeU32(@intCast(tag_count));
    for (0..tag_count) |ti| {
        try enc.writeU32(tag_member_names[ti].index());
        try enc.writeU32(tag_qual_names[ti].index());
        try enc.writeU32(mod.types.memberOwnerType(@intCast(ti)).index());
        try enc.writeU32(mod.types.tags.payloads.items[ti].index());
    }

    // Globals
    try enc.writeU32(@intCast(mod.globals.items.len + lowerer.extra_globals.items.len));
    for (mod.globals.items, 0..) |g, gi| {
        const init_val = eval_inits[gi];
        try enc.writeU32(g.name.index());
        try enc.writeU32(g.ty.index());
        var flags: u8 = 0;
        if (g.is_extern) flags |= 1 << 0;
        if (g.is_const) flags |= 1 << 1;
        if (g.is_thread_local) flags |= 1 << 2;
        if (g.is_export) flags |= 1 << 3;
        if (init_val != null) flags |= 1 << 4;
        if (g.alignment != null) flags |= 1 << 5;
        try enc.writeU8(flags);
        if (g.alignment) |al| try enc.writeU32(al);
        if (init_val) |iv| try enc.writeConst(&mod.types, g.ty, iv);
    }
    for (lowerer.extra_globals.items) |sg| {
        try enc.writeU32(sg.name.index());
        try enc.writeU32(sg.ty.index());
        const flags: u8 = if (sg.init_val != null) (1 << 4) else 0;
        try enc.writeU8(flags);
        if (sg.init_val) |iv| try enc.writeConst(&mod.types, sg.ty, iv);
    }

    // Functions
    var reach = try reachability.compute(alloc, mod);
    defer reach.deinit();

    try enc.writeU32(@intCast(mod.functions.items.len));
    for (mod.functions.items, 0..) |f, fi| {
        const fid = inst.FuncId.fromIndex(@intCast(fi));
        const emit_body = !f.is_extern and !f.isComptimeOnly() and f.intrinsic == null and reach.emits(fid);
        try enc.writeU32(f.name.index());
        try enc.writeU32(f.ret.index());
        var flags: u8 = 0;
        if (f.is_extern) flags |= 1 << 0;
        if (emit_body) flags |= 1 << 1;
        if (f.has_implicit_ctx) flags |= 1 << 2;
        if (f.is_c_variadic) flags |= 1 << 3;
        if (f.is_naked) flags |= 1 << 4;
        try enc.writeU8(flags);
        try enc.writeU8(@intFromEnum(wireCallConv(f.call_conv)));
        try enc.writeU8(@intFromEnum(wireLinkage(f.linkage)));
        try enc.writeU32(@intCast(f.params.len));
        for (f.params) |p| {
            try enc.writeU32(p.name.index());
            try enc.writeU32(p.ty.index());
        }
        if (emit_body) {
            try enc.writeU32(@intCast(f.blocks.items.len));
            for (f.blocks.items) |blk| {
                try enc.writeU32(blk.name.index());
                try enc.writeU32(blk.first_ref);
                try enc.writeU32(@intCast(blk.params.len));
                for (blk.params) |pt| try enc.writeU32(pt.index());
                try enc.writeU32(@intCast(blk.insts.items.len));
                for (blk.insts.items) |ins| try encodeInst(&enc, &mod.types, ins);
            }
        }
    }

    return try enc.buf.toOwnedSlice(alloc);
}

test "optional refs encode with a presence byte" {
    var tt = TypeTable.init(std.testing.allocator);
    defer tt.deinit();
    var enc = Encoder{ .alloc = std.testing.allocator };
    defer enc.buf.deinit(std.testing.allocator);

    try encodeInst(&enc, &tt, .{
        .op = .{ .enum_init = .{ .tag = 7, .payload = .none } },
        .ty = .i64,
    });
    try std.testing.expectEqual(@as(usize, 1 + 4 + 4 + 4 + 8 + 1), enc.buf.items.len);
    try std.testing.expectEqual(@as(u8, 0), enc.buf.items[enc.buf.items.len - 1]);

    enc.buf.clearRetainingCapacity();
    try encodeInst(&enc, &tt, .{
        .op = .{ .closure_create = .{ .func = inst.FuncId.fromIndex(3), .env = .none } },
        .ty = .i64,
    });
    try std.testing.expectEqual(@as(usize, 1 + 4 + 4 + 4 + 4 + 1), enc.buf.items.len);
    try std.testing.expectEqual(@as(u8, 0), enc.buf.items[enc.buf.items.len - 1]);

    enc.buf.clearRetainingCapacity();
    try encodeInst(&enc, &tt, .{
        .op = .{ .closure_create = .{ .func = inst.FuncId.fromIndex(3), .env = Ref.fromIndex(9) } },
        .ty = .i64,
    });
    try std.testing.expectEqual(@as(usize, 1 + 4 + 4 + 4 + 4 + 1 + 4), enc.buf.items.len);
    try std.testing.expectEqual(@as(u8, 1), enc.buf.items[enc.buf.items.len - 5]);
    try std.testing.expectEqual(@as(u32, 9), std.mem.readInt(u32, enc.buf.items[enc.buf.items.len - 4 ..][0..4], .little));
}

test "wire enums pin explicit values for builtins and metadata" {
    try std.testing.expectEqual(@as(u16, 0), @intFromEnum(wireBuiltin(.math_sqrt)));
    try std.testing.expectEqual(@as(u16, 40), @intFromEnum(wireBuiltin(.trap)));
    try std.testing.expectEqual(@as(u16, 42), @intFromEnum(wireBuiltin(.mem_move)));
    try std.testing.expectEqual(@as(u16, 60), @intFromEnum(wireBuiltin(.@"@typeInfo")));
    try std.testing.expectEqual(@as(u8, 0), @intFromEnum(wireOptShape(.flag)));
    try std.testing.expectEqual(@as(u8, 3), @intFromEnum(wireOptShape(.slice)));
    try std.testing.expectEqual(@as(u8, 0), @intFromEnum(wireCallConv(.default)));
    try std.testing.expectEqual(@as(u8, 2), @intFromEnum(wireCallConv(.win64)));
    try std.testing.expectEqual(@as(u8, 1), @intFromEnum(wireLinkage(.external)));
    try std.testing.expectEqual(@as(u8, 4), @intFromEnum(wireAtomicOrdering(.seqCst)));
    try std.testing.expectEqual(@as(u8, 7), @intFromEnum(wireAtomicRmwKind(.xchg)));
}
