const std = @import("std");
const llvm = @import("../../llvm_api.zig");
const c = llvm.c;
const ir_types = @import("../../ir/types.zig");
const emit = @import("../../ir/emit_llvm.zig");
const llvm_types = @import("types.zig");

const TypeId = ir_types.TypeId;
const LLVMEmitter = emit.LLVMEmitter;

/// Parameter coercion. A backend `*LLVMEmitter` facade: it borrows the emitter for
/// the cached LLVM handles, the IR type table, the module data layout, and the
/// IR builder. `LLVMEmitter.{abiCoerceParamType, abiCoerceParamTypeEx,
/// abiCoerceDefaultParamType, needsByval, materializeByvalArg}` are thin
/// wrappers delegating here.
///
/// C calling convention aggregate coercion:
///   - String/slice {ptr, i64} → ptr when `is_extern_c_api`
///   - AArch64 homogeneous float or short-vector aggregate → `[k x base]`
///   - System V AMD64 (Linux/macOS x86-64): eightbyte classification into
///     integer / SSE scalar, `<2 x float>`, `{ lo, hi }`, `<N x T>`, or
///     indirect `byval` / `sret` (>16 B or insufficient parameter registers)
///   - Microsoft x64 (`@abi(.win64)`, and the C convention of an x86-64
///     Windows or UEFI target): 1, 2, 4 or 8 B → the integer of that size,
///     any other size → indirect pointer to a copy / `sret`
///   - Non-HFA AArch64: ≤8 B → `i64`, 9–16 B → `[2 x i64]` (`i128` when
///     16-byte aligned), >16 B → indirect pointer
///
/// The default sx ABI applies the same ≤8-byte non-HFA → i64 packing (see
/// `abiCoerceDefaultParamType`) so `{i8×4}` values like UI `Color` are not
/// expanded into four `i8` args that mis-spill on AArch64.
pub const AbiLowering = struct {
    e: *LLVMEmitter,
    /// The crossing follows the Microsoft x64 convention.
    win64: bool,

    /// How a C-boundary value crosses: as an LLVM type, or as a pointer to a
    /// copy the callee owns, returning through `sret`.
    pub const Crossing = union(enum) {
        direct: c.LLVMTypeRef,
        indirect,

        pub fn llvmType(self: Crossing, ptr_ty: c.LLVMTypeRef) c.LLVMTypeRef {
            return switch (self) {
                .direct => |ty| ty,
                .indirect => ptr_ty,
            };
        }
    };

    /// Remaining GP and SSE parameter registers for System V AMD64.
    pub const RegBudget = struct {
        gp: u8 = 6,
        sse: u8 = 8,

        pub fn init(uses_sret: bool) RegBudget {
            return .{ .gp = if (uses_sret) 5 else 6, .sse = 8 };
        }

        pub fn takeGp(self: *RegBudget, n: u8) void {
            self.gp -|= n;
        }
    };

    const SysVClass = enum { no_class, integer, sse, sseup, memory };

    const SysVEightbytes = struct {
        cls: [2]SysVClass = .{ .no_class, .no_class },
        has_f64: [2]bool = .{ false, false },
        vec16_ty: ?c.LLVMTypeRef = null,
    };

    /// An AAPCS64 homogeneous aggregate: `k` leaves of one `base`, which cross
    /// in `k` consecutive SIMD and FP registers as `[k x base]`.
    const Hfa = struct {
        base: c.LLVMTypeRef,
        k: u32,
    };

    /// The first leaf of a homogeneous aggregate, which every later leaf
    /// matches in kind and size.
    const Leaf = struct {
        base: c.LLVMTypeRef,
        size: usize,
        vector: bool,
    };

    pub fn isSysVX86_64(self: AbiLowering) bool {
        return self.e.target_config.isX86_64() and !self.win64;
    }

    pub fn usesLlvmByvalAttr(self: AbiLowering) bool {
        return self.isSysVX86_64();
    }

    pub fn initRegBudget(self: AbiLowering, uses_sret: bool) RegBudget {
        _ = self;
        return RegBudget.init(uses_sret);
    }

    pub fn abiCoerceParamType(self: AbiLowering, ir_ty: TypeId, llvm_ty: c.LLVMTypeRef) c.LLVMTypeRef {
        return self.abiCoerceParamTypeEx(ir_ty, llvm_ty, true);
    }

    /// Same as `abiCoerceParamType` but with an explicit
    /// `is_extern_c_api` knob. When true, sx `string` / `[]T` slices
    /// collapse to `ptr` — the libc convention where the user writes
    /// `string` to mean `char *` and the length is dropped. When
    /// false (sx-internal `@abi(.c)` like block trampolines), the
    /// full slice shape is preserved and goes through the general
    /// struct-coerce path.
    pub fn abiCoerceParamTypeEx(self: AbiLowering, ir_ty: TypeId, llvm_ty: c.LLVMTypeRef, is_extern_c_api: bool) c.LLVMTypeRef {
        return self.crossing(ir_ty, llvm_ty, is_extern_c_api, null).llvmType(self.e.cached_ptr);
    }

    /// Classify one C-ABI parameter, updating `budget` on System V AMD64 so
    /// aggregates that would split between registers and stack pass `byval`.
    pub fn classifyParam(self: AbiLowering, ir_ty: TypeId, llvm_ty: c.LLVMTypeRef, is_extern_c_api: bool, budget: *RegBudget) Crossing {
        return self.crossing(ir_ty, llvm_ty, is_extern_c_api, budget);
    }

    /// Whether a C-boundary value of `ir_ty` passes as a pointer to a copy the
    /// callee owns, and returns through `sret`. `is_extern_c_api` is
    /// `abiCoerceParamTypeEx`'s: an extern's slice is the pointer it collapses to.
    pub fn needsByval(self: AbiLowering, ir_ty: TypeId, raw_llvm_ty: c.LLVMTypeRef, is_extern_c_api: bool) bool {
        return self.crossing(ir_ty, raw_llvm_ty, is_extern_c_api, null) == .indirect;
    }

    fn crossing(self: AbiLowering, ir_ty: TypeId, llvm_ty: c.LLVMTypeRef, is_extern_c_api: bool, budget: ?*RegBudget) Crossing {
        // A C `va_list` parameter is one pointer-shaped word on every supported
        // target — the size buckets below would classify the cursor's storage
        // instead, and land on `byval` where clang passes a plain pointer.
        if (self.e.ir_mod.types.isCVariadicCursor(ir_ty)) {
            if (budget) |b| b.gp -|= 1;
            return .{ .direct = self.e.cached_ptr };
        }
        if (self.e.isMemoryResident(ir_ty)) return .indirect;
        const info = self.e.ir_mod.types.get(ir_ty);
        if (is_extern_c_api and info == .slice) {
            if (budget) |b| b.gp -|= 1;
            return .{ .direct = self.e.cached_ptr };
        }

        if (self.e.target_config.isWasm32()) {
            // WASM32: usize/isize are pointer-sized (i32 on wasm32).
            // Other integer types (i64, u64) keep their declared size — they represent
            // genuinely 64-bit values (SDL_WindowFlags, timestamps, etc.).
            if (ir_ty == .usize or ir_ty == .isize) return .{ .direct = self.e.cached_i32 };
            if (info == .@"union") {
                const member = self.wasmUnionMember(info.@"union") orelse return .indirect;
                return .{ .direct = member };
            }
            if (self.wasmPassesIndirectly(llvm_ty)) return .indirect;
            return .{ .direct = llvm_ty };
        }

        if (self.win64) return self.win64Crossing(ir_ty, llvm_ty);
        if (self.isSysVX86_64()) {
            return self.sysvCrossing(ir_ty, llvm_ty, budget);
        }

        const aarch64 = self.e.target_config.isAarch64();
        if (aarch64) {
            if (self.hfa(ir_ty)) |h| return .{ .direct = c.LLVMArrayType2(h.base, h.k) };
        }
        // A union crosses by its size, whatever its storage member.
        if (info != .@"union") {
            if (c.LLVMGetTypeKind(llvm_ty) != c.LLVMStructTypeKind) return .{ .direct = llvm_ty };
            if (isFlatFloatStruct(llvm_ty)) return .{ .direct = llvm_ty };
        }
        const dl = c.LLVMGetModuleDataLayout(self.e.llvm_module);
        const size = c.LLVMABISizeOfType(dl, llvm_ty);
        if (size <= 8) return .{ .direct = self.e.cached_i64 };
        if (size <= 16) {
            // AAPCS64 starts a 16-byte-aligned aggregate at an even register.
            if (aarch64 and c.LLVMABIAlignmentOfType(dl, llvm_ty) == 16) return .{ .direct = c.LLVMInt128TypeInContext(self.e.context) };
            return .{ .direct = c.LLVMArrayType2(self.e.cached_i64, 2) };
        }
        return .indirect;
    }

    /// Microsoft x64: an aggregate of 1, 2, 4 or 8 bytes crosses as the
    /// integer of its size, in a general register. An aggregate of any other
    /// size crosses as a pointer to a copy that the caller owns, and returns
    /// through `sret`.
    fn win64Crossing(self: AbiLowering, ir_ty: TypeId, llvm_ty: c.LLVMTypeRef) Crossing {
        const info = self.e.ir_mod.types.get(ir_ty);
        if (info != .@"union" and c.LLVMGetTypeKind(llvm_ty) != c.LLVMStructTypeKind) return .{ .direct = llvm_ty };
        const size = c.LLVMABISizeOfType(c.LLVMGetModuleDataLayout(self.e.llvm_module), llvm_ty);
        return switch (size) {
            0 => .{ .direct = llvm_ty },
            1 => .{ .direct = self.e.cached_i8 },
            2 => .{ .direct = self.e.cached_i16 },
            4 => .{ .direct = self.e.cached_i32 },
            8 => .{ .direct = self.e.cached_i64 },
            else => .indirect,
        };
    }

    fn sysvCrossing(self: AbiLowering, ir_ty: TypeId, llvm_ty: c.LLVMTypeRef, budget: ?*RegBudget) Crossing {
        const info = self.e.ir_mod.types.get(ir_ty);
        if (info != .@"union" and c.LLVMGetTypeKind(llvm_ty) != c.LLVMStructTypeKind) {
            if (budget) |b| {
                switch (c.LLVMGetTypeKind(llvm_ty)) {
                    c.LLVMFloatTypeKind, c.LLVMDoubleTypeKind, c.LLVMVectorTypeKind => b.sse -|= 1,
                    c.LLVMVoidTypeKind => {},
                    else => b.gp -|= 1,
                }
            }
            return .{ .direct = llvm_ty };
        }

        const dl = c.LLVMGetModuleDataLayout(self.e.llvm_module);
        const size = c.LLVMABISizeOfType(dl, llvm_ty);
        if (size == 0) return .{ .direct = llvm_ty };
        if (size > 16) return .indirect;

        var ebs = SysVEightbytes{};
        self.sysvClassifyType(ir_ty, 0, &ebs);
        if (ebs.cls[0] == .memory or ebs.cls[1] == .memory) return .indirect;
        if (ebs.cls[1] == .sseup and ebs.cls[0] != .sse) ebs.cls[1] = .sse;

        var need_gp: u8 = 0;
        var need_sse: u8 = 0;
        var coerced: c.LLVMTypeRef = undefined;

        if (ebs.cls[0] == .sse and ebs.cls[1] == .sseup) {
            need_sse = 1;
            coerced = ebs.vec16_ty orelse c.LLVMVectorType(self.e.cached_f64, 2);
        } else if (size <= 8) {
            const c0 = if (ebs.cls[0] == .no_class) SysVClass.integer else ebs.cls[0];
            if (c0 == .sse) need_sse = 1 else need_gp = 1;
            coerced = self.sysvEightbyteType(c0, ebs.has_f64[0], size);
        } else {
            const c0 = if (ebs.cls[0] == .no_class) SysVClass.integer else ebs.cls[0];
            const c1 = if (ebs.cls[1] == .no_class) SysVClass.integer else ebs.cls[1];
            if (c0 == .sse) need_sse += 1 else need_gp += 1;
            if (c1 == .sse) need_sse += 1 else need_gp += 1;
            var elems = [_]c.LLVMTypeRef{
                self.sysvEightbyteType(c0, ebs.has_f64[0], 8),
                self.sysvEightbyteType(c1, ebs.has_f64[1], size - 8),
            };
            coerced = c.LLVMStructTypeInContext(self.e.context, &elems, 2, 0);
        }

        if (budget) |b| {
            if (need_gp > b.gp or need_sse > b.sse) return .indirect;
            b.gp -= need_gp;
            b.sse -= need_sse;
        }
        return .{ .direct = coerced };
    }

    fn mergeSysVClass(slot: *SysVClass, incoming: SysVClass) void {
        if (slot.* == incoming or incoming == .no_class) return;
        if (slot.* == .no_class) {
            slot.* = incoming;
            return;
        }
        if (slot.* == .memory or incoming == .memory) {
            slot.* = .memory;
            return;
        }
        if (slot.* == .integer or incoming == .integer) {
            slot.* = .integer;
            return;
        }
        slot.* = .sse;
    }

    fn mergeSysVInteger(ebs: *SysVEightbytes, offset: u64, size: u64) void {
        if (size == 0) return;
        const first: usize = @intCast(offset / 8);
        const last: usize = @intCast((offset + size - 1) / 8);
        if (last >= 2) {
            ebs.cls[0] = .memory;
            return;
        }
        for (first..last + 1) |idx| mergeSysVClass(&ebs.cls[idx], .integer);
    }

    fn sysvEightbyteType(self: AbiLowering, cls: SysVClass, has_f64: bool, bytes: u64) c.LLVMTypeRef {
        return switch (cls) {
            .sse => if (bytes <= 4)
                self.e.cached_f32
            else if (has_f64)
                self.e.cached_f64
            else
                c.LLVMVectorType(self.e.cached_f32, 2),
            else => if (bytes <= 1)
                self.e.cached_i8
            else if (bytes <= 2)
                self.e.cached_i16
            else if (bytes <= 4)
                self.e.cached_i32
            else
                self.e.cached_i64,
        };
    }

    fn sysvClassifyType(self: AbiLowering, ty: TypeId, offset: u64, ebs: *SysVEightbytes) void {
        const dl = c.LLVMGetModuleDataLayout(self.e.llvm_module);
        const info = self.e.ir_mod.types.get(ty);
        switch (info) {
            .void => {},
            .f32 => {
                if (offset < 16) mergeSysVClass(&ebs.cls[@intCast(offset / 8)], .sse);
            },
            .f64 => {
                if (offset < 16) {
                    const idx: usize = @intCast(offset / 8);
                    mergeSysVClass(&ebs.cls[idx], .sse);
                    ebs.has_f64[idx] = true;
                }
            },
            .signed, .unsigned, .bool, .pointer, .many_pointer, .function, .@"error", .type_value => {
                mergeSysVInteger(ebs, offset, c.LLVMABISizeOfType(dl, self.e.toLLVMType(ty)));
            },
            .vector => self.sysvClassifyLLVM(self.e.toLLVMType(ty), offset, ebs),
            .array => |a| {
                const elem_llvm = self.e.fieldLLVMType(a.element);
                const stride = c.LLVMABISizeOfType(dl, elem_llvm);
                for (0..a.storageLen()) |i| {
                    self.sysvClassifyType(a.element, offset + i * stride, ebs);
                }
            },
            .@"struct" => |s| {
                const struct_llvm = self.e.toLLVMType(ty);
                if (c.LLVMGetTypeKind(struct_llvm) == c.LLVMStructTypeKind and
                    c.LLVMCountStructElementTypes(struct_llvm) == s.fields.len)
                {
                    for (s.fields, 0..) |f, i| {
                        const foff = c.LLVMOffsetOfElement(dl, struct_llvm, @intCast(i));
                        self.sysvClassifyType(f.ty, offset + foff, ebs);
                    }
                } else {
                    self.sysvClassifyLLVM(struct_llvm, offset, ebs);
                }
            },
            .@"union" => |u| {
                for (u.fields) |f| {
                    self.sysvClassifyType(f.ty, offset, ebs);
                }
            },
            else => {
                self.sysvClassifyLLVM(self.e.toLLVMType(ty), offset, ebs);
            },
        }
    }

    fn sysvClassifyLLVM(self: AbiLowering, llvm_ty: c.LLVMTypeRef, offset: u64, ebs: *SysVEightbytes) void {
        const dl = c.LLVMGetModuleDataLayout(self.e.llvm_module);
        switch (c.LLVMGetTypeKind(llvm_ty)) {
            c.LLVMVoidTypeKind => {},
            c.LLVMFloatTypeKind => {
                if (offset < 16) mergeSysVClass(&ebs.cls[@intCast(offset / 8)], .sse);
            },
            c.LLVMDoubleTypeKind => {
                if (offset < 16) {
                    const idx: usize = @intCast(offset / 8);
                    mergeSysVClass(&ebs.cls[idx], .sse);
                    ebs.has_f64[idx] = true;
                }
            },
            c.LLVMVectorTypeKind => {
                const vs = c.LLVMABISizeOfType(dl, llvm_ty);
                if (vs == 0) return;
                if (vs <= 4) {
                    mergeSysVInteger(ebs, offset, vs);
                } else if (vs == 16 and offset == 0) {
                    mergeSysVClass(&ebs.cls[0], .sse);
                    mergeSysVClass(&ebs.cls[1], .sseup);
                    if (ebs.vec16_ty == null) ebs.vec16_ty = llvm_ty;
                } else if (offset + vs <= 16 and offset / 8 == (offset + vs - 1) / 8) {
                    const idx: usize = @intCast(offset / 8);
                    mergeSysVClass(&ebs.cls[idx], .sse);
                    ebs.has_f64[idx] = true;
                } else {
                    ebs.cls[0] = .memory;
                }
            },
            c.LLVMStructTypeKind => {
                const n = c.LLVMCountStructElementTypes(llvm_ty);
                var i: c_uint = 0;
                while (i < n) : (i += 1) {
                    const foff = c.LLVMOffsetOfElement(dl, llvm_ty, i);
                    self.sysvClassifyLLVM(c.LLVMStructGetTypeAtIndex(llvm_ty, i), offset + foff, ebs);
                }
            },
            c.LLVMArrayTypeKind => {
                const elem = c.LLVMGetElementType(llvm_ty);
                const stride = c.LLVMABISizeOfType(dl, elem);
                const len = c.LLVMGetArrayLength2(llvm_ty);
                var i: u64 = 0;
                while (i < len) : (i += 1) {
                    self.sysvClassifyLLVM(elem, offset + i * stride, ebs);
                }
            },
            else => {
                mergeSysVInteger(ebs, offset, c.LLVMABISizeOfType(dl, llvm_ty));
            },
        }
    }

    /// Default (sx-internal) ABI param coercion. Packs ≤8-byte non-HFA
    /// structs into `i64` so AArch64 does not expand `{i8,i8,i8,i8}` into
    /// four `i8` args that mis-spill when a second such param overflows the
    /// integer registers. Leaves string/slice fat pointers,
    /// HFAs, mid-size, and large structs as their raw LLVM types — those
    /// paths are already correct without C-style register packing.
    pub fn abiCoerceDefaultParamType(self: AbiLowering, ir_ty: TypeId, llvm_ty: c.LLVMTypeRef) c.LLVMTypeRef {
        if (self.e.isMemoryResident(ir_ty) or self.e.holdsWideVector(ir_ty)) return self.e.cached_ptr;
        if (self.e.target_config.isWasm32()) return llvm_ty;
        switch (self.e.ir_mod.types.get(ir_ty)) {
            .slice => return llvm_ty,
            else => {},
        }
        if (c.LLVMGetTypeKind(llvm_ty) != c.LLVMStructTypeKind) return llvm_ty;
        if (isFlatFloatStruct(llvm_ty)) return llvm_ty;
        const size = c.LLVMABISizeOfType(
            c.LLVMGetModuleDataLayout(self.e.llvm_module),
            llvm_ty,
        );
        if (size <= 8) return self.e.cached_i64;
        return llvm_ty;
    }

    /// A first-class struct of one to four fields, all `float` or all `double`.
    fn isFlatFloatStruct(llvm_ty: c.LLVMTypeRef) bool {
        const n_fields = c.LLVMCountStructElementTypes(llvm_ty);
        if (n_fields < 1 or n_fields > 4) return false;
        var all_float = true;
        var all_double = true;
        var fi: c_uint = 0;
        while (fi < n_fields) : (fi += 1) {
            const ft = c.LLVMStructGetTypeAtIndex(llvm_ty, fi);
            const fk = c.LLVMGetTypeKind(ft);
            if (fk != c.LLVMFloatTypeKind) all_float = false;
            if (fk != c.LLVMDoubleTypeKind) all_double = false;
        }
        return all_float or all_double;
    }

    /// A struct or union whose leaves, through members and arrays, are one to
    /// four floats of one type or vectors of one size (8 or 16 bytes), and
    /// fill it. Struct members add their leaves, union members take the
    /// largest count, arrays multiply, and members of no size are skipped.
    fn hfa(self: AbiLowering, ir_ty: TypeId) ?Hfa {
        switch (self.e.ir_mod.types.get(ir_ty)) {
            .@"struct", .@"union" => {},
            else => return null,
        }
        var first: ?Leaf = null;
        const k = self.homogeneousLeaves(ir_ty, &first) orelse return null;
        if (k == 0 or k > 4) return null;
        return .{ .base = first.?.base, .k = @intCast(k) };
    }

    /// The leaf count of `ty` when each leaf matches `first`, which the first
    /// leaf sets; null when `ty` is not homogeneous.
    fn homogeneousLeaves(self: AbiLowering, ty: TypeId, first: *?Leaf) ?u64 {
        const types = &self.e.ir_mod.types;
        return switch (types.get(ty)) {
            .f32, .f64 => self.matchLeaf(ty, false, first),
            .vector => self.matchLeaf(ty, true, first),
            .array => |a| (self.homogeneousLeaves(a.element, first) orelse return null) * a.storageLen(),
            .@"struct" => |s| self.memberLeaves(ty, s.fields, false, first),
            .@"union" => |u| self.memberLeaves(ty, u.fields, true, first),
            else => null,
        };
    }

    fn memberLeaves(self: AbiLowering, ty: TypeId, fields: []const ir_types.TypeInfo.StructInfo.Field, is_union: bool, first: *?Leaf) ?u64 {
        const types = &self.e.ir_mod.types;
        var k: u64 = 0;
        for (fields) |f| {
            if (types.typeSizeBytes(f.ty) == 0) continue;
            const n = self.homogeneousLeaves(f.ty, first) orelse return null;
            k = if (is_union) @max(k, n) else k + n;
        }
        const leaf = first.* orelse return null;
        if (leaf.size * k != types.typeSizeBytes(ty)) return null;
        return k;
    }

    fn matchLeaf(self: AbiLowering, ty: TypeId, vector: bool, first: *?Leaf) ?u64 {
        const types = &self.e.ir_mod.types;
        const size = types.typeSizeBytes(ty);
        if (vector and size != 8 and size != 16) return null;
        if (first.*) |leaf| {
            if (leaf.vector != vector or leaf.size != size) return null;
            return 1;
        }
        const base = if (vector) blk: {
            // A vector whose lane count is not a power of two widens to its storage.
            const element = types.get(ty).vector.element;
            const lanes = size / types.typeSizeBytes(element);
            break :blk c.LLVMVectorType(self.e.toLLVMType(element), @intCast(lanes));
        } else self.e.toLLVMType(ty);
        first.* = .{ .base = base, .size = size, .vector = vector };
        return 1;
    }

    /// The one-field struct of a wasm32 union's only member, when C passes the
    /// union as that struct's single element; null when C passes the union
    /// indirectly.
    fn wasmUnionMember(self: AbiLowering, u: ir_types.TypeInfo.UnionInfo) ?c.LLVMTypeRef {
        if (u.fields.len != 1) return null;
        var member = self.e.fieldLLVMType(u.fields[0].ty);
        const member_struct = c.LLVMStructTypeInContext(self.e.context, &member, 1, 0);
        const dl = c.LLVMGetModuleDataLayout(self.e.llvm_module);
        if (!llvm_types.TypeLowering.isSingleElementStruct(dl, member_struct)) return null;
        return member_struct;
    }

    /// The wasm32 C ABI passes and returns every struct indirectly but an empty
    /// or single-element one, which it passes as that element.
    fn wasmPassesIndirectly(self: AbiLowering, llvm_ty: c.LLVMTypeRef) bool {
        if (c.LLVMGetTypeKind(llvm_ty) != c.LLVMStructTypeKind) return false;
        const dl = c.LLVMGetModuleDataLayout(self.e.llvm_module);
        if (c.LLVMABISizeOfType(dl, llvm_ty) == 0) return false;
        return !llvm_types.TypeLowering.isSingleElementStruct(dl, llvm_ty);
    }

    /// The copy of a by-value C argument its callee owns.
    pub fn materializeByvalArg(self: AbiLowering, val: c.LLVMValueRef, ir_ty: TypeId) c.LLVMValueRef {
        const tmp = self.e.residentSlot(ir_ty);
        if (self.e.isMemoryResident(ir_ty)) {
            self.e.copyResident(tmp, val, ir_ty);
        } else {
            _ = c.LLVMBuildStore(self.e.builder, val, tmp);
        }
        return tmp;
    }
};
