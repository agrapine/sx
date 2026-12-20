const std = @import("std");
const llvm = @import("../../llvm_api.zig");
const c = llvm.c;
const emit = @import("../../ir/emit_llvm.zig");

const LLVMEmitter = emit.LLVMEmitter;

/// The storage and the startup placement of the globals of
/// `LLVMEmitter.startup_aligned`, whose alignment is above the largest one that
/// the linker and the loader of the target give (`globalAlignLimit`).
///
/// Such a global becomes storage at the limit, with `alignment - limit` bytes
/// more. Code takes the first multiple of the alignment in the storage
/// (`LLVMEmitter.alignUp`). The constructor `__sx_aligned_globals_init` moves
/// the value of the global from the start of its storage to that address, and
/// writes each address of such a global that a static initializer holds: a
/// relocation cannot round an address up. A global with such an initializer
/// is writable.
pub const AlignedGlobals = struct {
    e: *LLVMEmitter,

    const Placed = struct {
        storage: c.LLVMValueRef,
        alignment: u32,
        size: u64,
        has_value: bool,
    };

    /// An address of the placed global `target`, plus `addend`, that the
    /// constructor writes at `offset` in `holder`: as a pointer, or as an
    /// integer of `int_ty`.
    const Fixup = struct {
        holder: c.LLVMValueRef,
        offset: u64,
        target: usize,
        addend: i64,
        int_ty: ?c.LLVMTypeRef,
    };

    const Address = struct {
        target: usize,
        addend: i64,
        int_ty: ?c.LLVMTypeRef,
    };

    pub fn emit(self: AlignedGlobals) void {
        const e = self.e;
        if (e.startup_aligned.count() == 0) return;
        const limit = e.target_config.globalAlignLimit().?;
        const dl = c.LLVMGetModuleDataLayout(e.llvm_module);

        var placed = std.ArrayList(Placed).empty;
        defer placed.deinit(e.alloc);
        for (0..e.ir_mod.globals.items.len) |i| {
            const alignment = e.startup_aligned.get(@intCast(i)) orelse continue;
            const global = e.global_map.get(@intCast(i)).?;
            const value_ty = c.LLVMGlobalGetValueType(global);
            const value = c.LLVMGetInitializer(global);
            const pad_ty = c.LLVMArrayType2(e.cached_i8, alignment - limit);
            var field_tys = [_]c.LLVMTypeRef{ value_ty, pad_ty };
            var fields = [_]c.LLVMValueRef{ value, c.LLVMConstNull(pad_ty) };
            const storage = c.LLVMAddGlobal(e.llvm_module, c.LLVMStructTypeInContext(e.context, &field_tys, field_tys.len, 1), "");
            c.LLVMSetInitializer(storage, c.LLVMConstStructInContext(e.context, &fields, fields.len, 1));
            c.LLVMSetLinkage(storage, c.LLVMGetLinkage(global));
            if (c.LLVMGetSection(global)) |section| c.LLVMSetSection(storage, section);
            c.LLVMSetAlignment(storage, limit);
            c.LLVMReplaceAllUsesWith(global, storage);
            var len: usize = 0;
            const name = e.alloc.dupe(u8, c.LLVMGetValueName2(global, &len)[0..len]) catch unreachable;
            defer e.alloc.free(name);
            c.LLVMDeleteGlobal(global);
            c.LLVMSetValueName2(storage, name.ptr, name.len);
            e.global_map.put(@intCast(i), storage) catch unreachable;
            placed.append(e.alloc, .{
                .storage = storage,
                .alignment = alignment,
                .size = c.LLVMABISizeOfType(dl, value_ty),
                .has_value = c.LLVMIsNull(value) == 0,
            }) catch unreachable;
        }

        var fixups = std.ArrayList(Fixup).empty;
        defer fixups.deinit(e.alloc);
        var holder = c.LLVMGetFirstGlobal(e.llvm_module);
        while (holder != null) : (holder = c.LLVMGetNextGlobal(holder)) {
            const value = c.LLVMGetInitializer(holder) orelse continue;
            const before = fixups.items.len;
            const unplaced = self.unplace(value, 0, holder, placed.items, &fixups);
            if (fixups.items.len == before) continue;
            c.LLVMSetInitializer(holder, unplaced);
            c.LLVMSetGlobalConstant(holder, 0);
        }

        var no_params: [0]c.LLVMTypeRef = .{};
        const ctor_ty = c.LLVMFunctionType(e.cached_void, &no_params, 0, 0);
        const ctor = c.LLVMAddFunction(e.llvm_module, "__sx_aligned_globals_init", ctor_ty);
        c.LLVMSetLinkage(ctor, c.LLVMInternalLinkage);
        c.LLVMPositionBuilderAtEnd(e.builder, c.LLVMAppendBasicBlockInContext(e.context, ctor, "entry"));
        var addresses = std.ArrayList(c.LLVMValueRef).empty;
        defer addresses.deinit(e.alloc);
        for (placed.items) |p| addresses.append(e.alloc, e.alignUp(p.storage, p.alignment)) catch unreachable;
        for (placed.items, addresses.items) |p, address| {
            if (p.has_value) _ = c.LLVMBuildMemMove(e.builder, address, p.alignment, p.storage, limit, c.LLVMConstInt(e.cached_i64, p.size, 0));
        }
        for (fixups.items) |f| {
            const base = for (placed.items, addresses.items) |p, address| {
                if (p.storage == f.holder) break address;
            } else f.holder;
            var at = [_]c.LLVMValueRef{c.LLVMConstInt(e.cached_i64, f.offset, 0)};
            const slot = c.LLVMBuildGEP2(e.builder, e.cached_i8, base, &at, at.len, "slot");
            var address = addresses.items[f.target];
            if (f.addend != 0) {
                var by = [_]c.LLVMValueRef{c.LLVMConstInt(e.cached_i64, @bitCast(f.addend), 1)};
                address = c.LLVMBuildGEP2(e.builder, e.cached_i8, address, &by, by.len, "part");
            }
            if (f.int_ty) |int_ty| address = c.LLVMBuildPtrToInt(e.builder, address, int_ty, "word");
            c.LLVMSetAlignment(c.LLVMBuildStore(e.builder, address, slot), 1);
        }
        _ = c.LLVMBuildRetVoid(e.builder);

        // The JIT runs no `@llvm.global_ctors`, and a second run would move
        // the values again.
        if (e.target_config.is_aot) e.appendGlobalCtor(ctor) else e.injectCtorIntoMain(ctor, ctor_ty);
    }

    /// `value` at `offset` in the initializer of `holder`, with a null in
    /// place of each address of a placed global, and a fixup for it.
    fn unplace(self: AlignedGlobals, value: c.LLVMValueRef, offset: u64, holder: c.LLVMValueRef, placed: []const Placed, fixups: *std.ArrayList(Fixup)) c.LLVMValueRef {
        const e = self.e;
        if (self.placedAddress(value, placed)) |address| {
            fixups.append(e.alloc, .{ .holder = holder, .offset = offset, .target = address.target, .addend = address.addend, .int_ty = address.int_ty }) catch unreachable;
            return c.LLVMConstNull(c.LLVMTypeOf(value));
        }
        const dl = c.LLVMGetModuleDataLayout(e.llvm_module);
        const ty = c.LLVMTypeOf(value);
        const is_struct = c.LLVMIsAConstantStruct(value) != null;
        if (!is_struct and c.LLVMIsAConstantArray(value) == null) return value;
        const count: usize = if (is_struct) c.LLVMCountStructElementTypes(ty) else @intCast(c.LLVMGetArrayLength2(ty));
        var elems = std.ArrayList(c.LLVMValueRef).empty;
        defer elems.deinit(e.alloc);
        var changed = false;
        for (0..count) |i| {
            const elem = c.LLVMGetOperand(value, @intCast(i));
            const at: u64 = if (is_struct)
                c.LLVMOffsetOfElement(dl, ty, @intCast(i))
            else
                @as(u64, i) * c.LLVMABISizeOfType(dl, c.LLVMGetElementType(ty));
            const unplaced = self.unplace(elem, offset + at, holder, placed, fixups);
            if (unplaced != elem) changed = true;
            elems.append(e.alloc, unplaced) catch unreachable;
        }
        if (!changed) return value;
        return if (is_struct)
            c.LLVMConstNamedStruct(ty, elems.items.ptr, @intCast(count))
        else
            c.LLVMConstArray2(c.LLVMGetElementType(ty), elems.items.ptr, count);
    }

    /// The placed global that `value` holds an address of: the global, a
    /// constant `getelementptr` of it, or either as an integer.
    fn placedAddress(self: AlignedGlobals, value: c.LLVMValueRef, placed: []const Placed) ?Address {
        var pointer = value;
        var int_ty: ?c.LLVMTypeRef = null;
        if (c.LLVMIsAConstantExpr(pointer) != null and c.LLVMGetConstOpcode(pointer) == c.LLVMPtrToInt) {
            int_ty = c.LLVMTypeOf(pointer);
            pointer = c.LLVMGetOperand(pointer, 0);
        }
        var addend: i64 = 0;
        if (c.LLVMIsAConstantExpr(pointer) != null and c.LLVMGetConstOpcode(pointer) == c.LLVMGetElementPtr) {
            addend = self.gepOffset(pointer);
            pointer = c.LLVMGetOperand(pointer, 0);
        }
        for (placed, 0..) |p, k| {
            if (p.storage == pointer) return .{ .target = k, .addend = addend, .int_ty = int_ty };
        }
        return null;
    }

    /// The byte offset that the constant `getelementptr` `gep` adds to its
    /// base.
    fn gepOffset(self: AlignedGlobals, gep: c.LLVMValueRef) i64 {
        const dl = c.LLVMGetModuleDataLayout(self.e.llvm_module);
        var ty = c.LLVMGetGEPSourceElementType(gep);
        var offset: i64 = c.LLVMConstIntGetSExtValue(c.LLVMGetOperand(gep, 1)) * @as(i64, @intCast(c.LLVMABISizeOfType(dl, ty)));
        for (1..c.LLVMGetNumIndices(gep)) |i| {
            const index = c.LLVMConstIntGetSExtValue(c.LLVMGetOperand(gep, @intCast(i + 1)));
            if (c.LLVMGetTypeKind(ty) == c.LLVMStructTypeKind) {
                offset += @intCast(c.LLVMOffsetOfElement(dl, ty, @intCast(index)));
                ty = c.LLVMStructGetTypeAtIndex(ty, @intCast(index));
            } else {
                ty = c.LLVMGetElementType(ty);
                offset += index * @as(i64, @intCast(c.LLVMABISizeOfType(dl, ty)));
            }
        }
        return offset;
    }
};
