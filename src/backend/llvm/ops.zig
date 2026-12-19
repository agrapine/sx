const std = @import("std");
const llvm = @import("../../llvm_api.zig");
const c = llvm.c;
const emit = @import("../../ir/emit_llvm.zig");
const ir_inst = @import("../../ir/inst.zig");
const ir_types = @import("../../ir/types.zig");
const comptime_vm = @import("../../ir/comptime_vm.zig");
const Reflection = @import("reflection.zig").Reflection;

const LLVMEmitter = emit.LLVMEmitter;
const Inst = ir_inst.Inst;
const BinOp = ir_inst.BinOp;
const SeqCmp = ir_inst.SeqCmp;
const UnaryOp = ir_inst.UnaryOp;
const Aggregate = ir_inst.Aggregate;
const FieldAccess = ir_inst.FieldAccess;
const EnumInit = ir_inst.EnumInit;
const Subslice = ir_inst.Subslice;
const Store = ir_inst.Store;
const AtomicLoad = ir_inst.AtomicLoad;
const AtomicStore = ir_inst.AtomicStore;
const AtomicRmw = ir_inst.AtomicRmw;
const AtomicCmpxchg = ir_inst.AtomicCmpxchg;
const AtomicFence = ir_inst.AtomicFence;
const VaCopy = ir_inst.VaCopy;
const Conversion = ir_inst.Conversion;
const GlobalId = ir_inst.GlobalId;
const GlobalSet = ir_inst.GlobalSet;
const SetLayoutOf = ir_inst.SetLayoutOf;
const SetMemberOf = ir_inst.SetMemberOf;
const OpenSetTypeId = ir_inst.OpenSetTypeId;
const ConformanceLookup = ir_inst.ConformanceLookup;
const FuncId = ir_inst.FuncId;
const Call = ir_inst.Call;
const CallIndirect = ir_inst.CallIndirect;
const ObjcMsgSend = ir_inst.ObjcMsgSend;
const JniMsgSend = ir_inst.JniMsgSend;
const InlineAsm = ir_inst.InlineAsm;
const BuiltinCall = ir_inst.BuiltinCall;
const TriOp = ir_inst.TriOp;
const Branch = ir_inst.Branch;
const CondBranch = ir_inst.CondBranch;
const SwitchBranch = ir_inst.SwitchBranch;
const BoxAny = ir_inst.BoxAny;
const MakeAny = ir_inst.MakeAny;
const ClosureCreate = ir_inst.ClosureCreate;
const BlockParam = ir_inst.BlockParam;
const TypeId = ir_types.TypeId;
const StringId = ir_types.StringId;
const Ref = ir_inst.Ref;

/// Instruction-emission handlers for `emitInst`: every opcode group — the
/// constant, arithmetic, bitwise, comparison, logical, memory, globals,
/// conversion, pointer, and call opcodes (direct/indirect/objc/jni dispatch
/// plus builtin, compiler, and closure calls), the aggregate ops (struct,
/// enum, union, array/slice, tuple, and optional), and the terminators,
/// box/unbox-Any, reflection, switch-branch, closure-creation, vector,
/// block-param, and misc ops. A backend `*LLVMEmitter` facade (field `e`):
/// each method emits one opcode's LLVM IR via `self.e.*`. The shared infra
/// these bodies call back into (`mapRef`/`resolveRef`/`advanceRefCounter`/
/// `getBlock`/`emitCmp`/`emitCmpOrdered`/`emitStrCmp`/
/// `emitStringConstant`/`reflection`/`emitConversion`/`coerceArg`/
/// `getRefIRType`/`loadJniFn`/`extractSlicePtr`/`emitJniConstructor`/
/// `emitFailableMainRet`/`emitFieldValueGet`/`resolveAggregate`/
/// `resolveGepStructType`) stays on `LLVMEmitter`. `emitInst`'s arms reach
/// these via `self.ops()`.
pub const Ops = struct {
    e: *LLVMEmitter,

    // ── Constants ───────────────────────────────────────────
    pub fn emitConstInt(self: Ops, instruction: *const Inst, val: i64) void {
        const ty = self.e.toLLVMType(instruction.ty);
        const kind = c.LLVMGetTypeKind(ty);
        const llvm_val = if (kind == c.LLVMIntegerTypeKind)
            c.LLVMConstInt(ty, @bitCast(val), 1)
        else if (kind == c.LLVMPointerTypeKind)
            c.LLVMConstNull(ty)
        else if (self.e.ir_mod.types.isPayloadCarryingChannel(instruction.ty)) blk: {
            // A channel constant carries the value in its tag word over a
            // zeroed payload area.
            var elems = [_]c.LLVMValueRef{
                c.LLVMConstInt(c.LLVMStructGetTypeAtIndex(ty, 0), @bitCast(val), 1),
                c.LLVMConstNull(c.LLVMStructGetTypeAtIndex(ty, 1)),
            };
            break :blk self.e.constantOf(instruction.ty, c.LLVMConstStructInContext(self.e.context, &elems, 2, 0));
        } else if (self.e.isMemoryResident(instruction.ty))
            self.e.undefOf(instruction.ty)
        else
            // void or other non-integer type: emit i64 0 as unused placeholder
            c.LLVMConstInt(c.LLVMInt64TypeInContext(self.e.context), 0, 0);
        self.e.mapRef(llvm_val);
    }

    pub fn emitConstFloat(self: Ops, instruction: *const Inst, val: f64) void {
        const ty = self.e.toLLVMType(instruction.ty);
        const llvm_val = c.LLVMConstReal(ty, val);
        self.e.mapRef(llvm_val);
    }

    pub fn emitConstBool(self: Ops, val: bool) void {
        const llvm_val = c.LLVMConstInt(self.e.cached_i1, @intFromBool(val), 0);
        self.e.mapRef(llvm_val);
    }

    pub fn emitIsComptime(self: Ops) void {
        // Compiled code is never the comptime interpreter → constant
        // `false`. A `if @comptime.active { … }` branch becomes dead.
        self.e.mapRef(c.LLVMConstInt(self.e.cached_i1, 0, 0));
    }

    pub fn emitInterpPrintFrames(self: Ops) void {
        // No interpreter stack in compiled code; this only ever sits in
        // a dead `@comptime.active` branch. Emit nothing.
        self.e.advanceRefCounter();
    }

    pub fn emitTraceFrame(self: Ops, instruction: *const Inst) void {
        self.e.mapRef(self.e.reflection().emitTraceFrame(instruction));
    }

    pub fn emitTraceResolve(self: Ops, u: UnaryOp) void {
        // The operand is a `Frame*` stamped in by `.trace_frame` (as
        // i64); reinterpret and load it.
        const raw = self.e.resolveRef(u.operand);
        const frame_ty = self.e.getFrameStructType();
        const ptr = c.LLVMBuildIntToPtr(self.e.builder, raw, self.e.cached_ptr, "frame.ptr");
        self.e.mapRef(c.LLVMBuildLoad2(self.e.builder, frame_ty, ptr, "frame.val"));
    }

    /// A string literal's bytes at the type the destination decided: the
    /// `[N:0]u8` array value, or the `{ptr, len}` view it decays to.
    pub fn emitConstString(self: Ops, instruction: *const Inst, str_id: StringId) void {
        const str = self.e.ir_mod.types.getString(str_id);
        if (!instruction.ty.isBuiltin() and self.e.ir_mod.types.get(instruction.ty) == .array) {
            self.e.mapRef(self.e.constantOf(instruction.ty, self.e.emitTerminatedBytes(str)));
            return;
        }
        self.e.mapRef(self.e.emitStringConstant(str));
    }

    pub fn emitConstNull(self: Ops, instruction: *const Inst) void {
        if (instruction.ty == .void) return self.e.mapRef(c.LLVMConstNull(self.e.cached_ptr));
        self.e.mapRef(self.e.constantOf(instruction.ty, self.e.nullConstOf(instruction.ty)));
    }

    pub fn emitConstUndef(self: Ops, instruction: *const Inst) void {
        if (self.e.isMemoryResident(instruction.ty)) {
            self.e.undef_refs.put(self.e.ref_counter, {}) catch unreachable;
            self.e.mapRef(self.e.residentSlot(instruction.ty));
        } else if (instruction.ty == .void) {
            // void has no value — map to undef i64 as placeholder
            self.e.mapRef(c.LLVMGetUndef(self.e.cached_i64));
        } else {
            const ty = self.e.toLLVMType(instruction.ty);
            const llvm_val = c.LLVMGetUndef(ty);
            self.e.mapRef(llvm_val);
        }
    }

    pub fn emitConstType(self: Ops, tid: TypeId) void {
        // A Type value is an 8-byte handle: a bare i64 carrying `tid.index()`
        // (the `.type_value` builtin TypeId), distinct from the 16-byte boxed
        // `.any`. Flowing a Type into an `Any` slot boxes it via the standard
        // box-any coercion (`{ tag = .any.index(), value = tid }`); `case type:`
        // in `anyToString` then matches tag == `.any.index()`, and runtime
        // `type_name(t)` reads the TypeId through `reflectArgTypeId` (`.bare`
        // when the arg is `.type_value`, `.boxed` when it is an Any).
        const val = c.LLVMConstInt(self.e.cached_i64, tid.index(), 0);
        self.e.mapRef(val);
    }

    /// The size or alignment of a type an open set's layout decides. The IR
    /// carries the type and the number is read HERE, from the frozen layout, so
    /// the whole program agrees on one answer.
    pub fn emitOpenSetLayout(self: Ops, q: SetLayoutOf) void {
        if (!self.e.ir_mod.open_sets_final)
            std.debug.panic("emitOpenSetLayout: '{s}' is measured before the program's open sets froze", .{
                self.e.ir_mod.types.typeName(q.measured),
            });
        const table = &self.e.ir_mod.types;
        const value: i64 = switch (q.query) {
            .size => @intCast(table.typeSizeBytes(q.measured)),
            .alignment => @intCast(table.typeAlignBytes(q.measured)),
        };
        self.e.mapRef(c.LLVMConstInt(self.e.cached_i64, @bitCast(value), 0));
    }

    /// The member's tag inside its set: the one place a literal set tag exists.
    /// The IR carries the pair and the freeze's numbering resolves it here.
    pub fn emitOpenSetTagOf(self: Ops, t: SetMemberOf) void {
        const tag = self.e.ir_mod.open_set_tags.get(.{ .set = t.set, .member = t.member }) orelse
            std.debug.panic("emitOpenSetTagOf: '{s}' has no tag in '{s}' — a type that is not a member of the frozen set has no tag", .{
                self.e.ir_mod.types.typeName(t.member),
                self.e.ir_mod.types.typeName(t.set),
            });
        self.e.mapRef(c.LLVMConstInt(self.e.cached_i64, @bitCast(tag), 0));
    }

    pub fn emitOpenSetTypeId(self: Ops, instruction: *const Inst, t: OpenSetTypeId) void {
        const llvm_global = self.e.global_map.get(t.table.index()) orelse {
            self.e.mapRef(self.e.undefOf(instruction.ty));
            return;
        };
        const tag = self.e.resolveRef(t.tag);
        var idx = [_]c.LLVMValueRef{tag};
        const slot = c.LLVMBuildInBoundsGEP2(self.e.builder, self.e.cached_i64, llvm_global, &idx, 1, "set.tid.slot");
        self.e.mapRef(c.LLVMBuildLoad2(self.e.builder, self.e.cached_i64, slot, "set.tid"));
    }

    /// One row of a contract's conformance table. A tag past the last row reads
    /// as non-conforming: the table is sized to the type space at the freeze,
    /// and a wider tag names nothing the program declared.
    pub fn emitConformanceLookup(self: Ops, instruction: *const Inst, t: ConformanceLookup) void {
        const result_ty = self.e.toLLVMType(instruction.ty);
        const llvm_global = self.e.global_map.get(t.table.index()) orelse {
            self.e.mapRef(c.LLVMConstNull(result_ty));
            return;
        };
        const rows = self.e.ir_mod.globals.items[t.table.index()].ty;
        const n: u64 = switch (self.e.ir_mod.types.get(rows)) {
            .array => |a| a.length,
            else => 0,
        };
        const row_ty = if (t.row == .vtable) self.e.cached_ptr else self.e.cached_i1;
        const tag = self.e.resolveRef(t.tag);
        const in_range = c.LLVMBuildICmp(self.e.builder, c.LLVMIntULT, tag, c.LLVMConstInt(self.e.cached_i64, n, 0), "conf.in.range");
        // A GEP past the end is poison even when its load is never used, so the
        // index is clamped and the range test selects the answer.
        const zero = c.LLVMConstInt(self.e.cached_i64, 0, 0);
        const safe = c.LLVMBuildSelect(self.e.builder, in_range, tag, zero, "conf.idx");
        var idx = [_]c.LLVMValueRef{safe};
        const slot = c.LLVMBuildInBoundsGEP2(self.e.builder, row_ty, llvm_global, &idx, 1, "conf.slot");
        const row = c.LLVMBuildLoad2(self.e.builder, row_ty, slot, "conf.row");
        self.e.mapRef(c.LLVMBuildSelect(self.e.builder, in_range, row, c.LLVMConstNull(row_ty), "conf"));
    }

    // ── Arithmetic ─────────────────────────────────────────
    pub fn emitAdd(self: Ops, instruction: *const Inst, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        const is_float = emit.isFloatOrVecFloat(instruction.ty, &self.e.ir_mod.types);
        const result = if (is_float)
            c.LLVMBuildFAdd(self.e.builder, lhs, rhs, "fadd")
        else
            c.LLVMBuildAdd(self.e.builder, lhs, rhs, "add");
        self.e.mapRef(result);
    }

    pub fn emitSub(self: Ops, instruction: *const Inst, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        const is_float = emit.isFloatOrVecFloat(instruction.ty, &self.e.ir_mod.types);
        const result = if (is_float)
            c.LLVMBuildFSub(self.e.builder, lhs, rhs, "fsub")
        else
            c.LLVMBuildSub(self.e.builder, lhs, rhs, "sub");
        self.e.mapRef(result);
    }

    pub fn emitMul(self: Ops, instruction: *const Inst, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        const is_float = emit.isFloatOrVecFloat(instruction.ty, &self.e.ir_mod.types);
        const result = if (is_float)
            c.LLVMBuildFMul(self.e.builder, lhs, rhs, "fmul")
        else
            c.LLVMBuildMul(self.e.builder, lhs, rhs, "mul");
        self.e.mapRef(result);
    }

    pub fn emitDiv(self: Ops, instruction: *const Inst, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        const is_float = emit.isFloatOrVecFloat(instruction.ty, &self.e.ir_mod.types);
        const result = if (is_float)
            c.LLVMBuildFDiv(self.e.builder, lhs, rhs, "fdiv")
        else if (self.e.ir_mod.types.integerLaneLayout(instruction.ty).?.signed)
            c.LLVMBuildSDiv(self.e.builder, lhs, rhs, "sdiv")
        else
            c.LLVMBuildUDiv(self.e.builder, lhs, rhs, "udiv");
        self.e.mapRef(result);
    }

    pub fn emitMod(self: Ops, instruction: *const Inst, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        const is_float = emit.isFloatOrVecFloat(instruction.ty, &self.e.ir_mod.types);
        const result = if (is_float)
            c.LLVMBuildFRem(self.e.builder, lhs, rhs, "fmod")
        else if (self.e.ir_mod.types.integerLaneLayout(instruction.ty).?.signed)
            c.LLVMBuildSRem(self.e.builder, lhs, rhs, "srem")
        else
            c.LLVMBuildURem(self.e.builder, lhs, rhs, "urem");
        self.e.mapRef(result);
    }

    pub fn emitNeg(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const operand = self.e.resolveRef(un.operand);
        const is_float = emit.isFloatOrVecFloat(instruction.ty, &self.e.ir_mod.types);
        const result = if (is_float)
            c.LLVMBuildFNeg(self.e.builder, operand, "fneg")
        else
            c.LLVMBuildNeg(self.e.builder, operand, "neg");
        self.e.mapRef(result);
    }

    // ── Bitwise ────────────────────────────────────────────
    pub fn emitBitAnd(self: Ops, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        self.e.mapRef(c.LLVMBuildAnd(self.e.builder, lhs, rhs, "and"));
    }

    pub fn emitBitOr(self: Ops, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        self.e.mapRef(c.LLVMBuildOr(self.e.builder, lhs, rhs, "or"));
    }

    pub fn emitBitXor(self: Ops, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        self.e.mapRef(c.LLVMBuildXor(self.e.builder, lhs, rhs, "xor"));
    }

    pub fn emitBitNot(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const operand = self.e.resolveRef(un.operand);
        // A bool lane is a byte, 0 or 1: its complement flips the low bit only.
        if (self.e.ir_mod.types.isBoolVector(instruction.ty)) {
            const ones = c.LLVMConstAllOnes(c.LLVMVectorType(self.e.cached_i1, c.LLVMGetVectorSize(c.LLVMTypeOf(operand))));
            const low = c.LLVMBuildZExt(self.e.builder, ones, c.LLVMTypeOf(operand), "ones");
            return self.e.mapRef(c.LLVMBuildXor(self.e.builder, operand, low, "not"));
        }
        self.e.mapRef(c.LLVMBuildNot(self.e.builder, operand, "not"));
    }

    pub fn emitShl(self: Ops, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        self.e.mapRef(c.LLVMBuildShl(self.e.builder, lhs, rhs, "shl"));
    }

    pub fn emitShr(self: Ops, instruction: *const Inst, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        const layout = self.e.ir_mod.types.integerLaneLayout(instruction.ty);
        const result = if (layout != null and layout.?.signed)
            c.LLVMBuildAShr(self.e.builder, lhs, rhs, "ashr")
        else
            c.LLVMBuildLShr(self.e.builder, lhs, rhs, "lshr");
        self.e.mapRef(result);
    }

    // ── Comparisons ───────────────────────────────────────
    pub fn emitCmpEq(self: Ops, instruction: *const Inst, bin: BinOp) void {
        self.e.emitCmp(bin, instruction.ty, c.LLVMIntEQ, c.LLVMRealOEQ);
    }

    pub fn emitCmpNe(self: Ops, instruction: *const Inst, bin: BinOp) void {
        // Float `!=` is UNORDERED not-equal: true if either operand is NaN, so
        // `nan != nan` is true (IEEE 754 / the `x != x` NaN idiom) and `!=` stays
        // the exact complement of `==` (OEQ). UNE == ONE for all non-NaN operands.
        self.e.emitCmp(bin, instruction.ty, c.LLVMIntNE, c.LLVMRealUNE);
    }

    pub fn emitCmpLt(self: Ops, instruction: *const Inst, bin: BinOp) void {
        self.e.emitCmpOrdered(bin, instruction.ty, c.LLVMIntSLT, c.LLVMIntULT, c.LLVMRealOLT);
    }

    pub fn emitCmpLe(self: Ops, instruction: *const Inst, bin: BinOp) void {
        self.e.emitCmpOrdered(bin, instruction.ty, c.LLVMIntSLE, c.LLVMIntULE, c.LLVMRealOLE);
    }

    pub fn emitCmpGt(self: Ops, instruction: *const Inst, bin: BinOp) void {
        self.e.emitCmpOrdered(bin, instruction.ty, c.LLVMIntSGT, c.LLVMIntUGT, c.LLVMRealOGT);
    }

    pub fn emitCmpGe(self: Ops, instruction: *const Inst, bin: BinOp) void {
        self.e.emitCmpOrdered(bin, instruction.ty, c.LLVMIntSGE, c.LLVMIntUGE, c.LLVMRealOGE);
    }

    pub fn emitStrEq(self: Ops, cmp: SeqCmp) void {
        self.e.emitStrCmp(cmp, true);
    }

    pub fn emitStrNe(self: Ops, cmp: SeqCmp) void {
        self.e.emitStrCmp(cmp, false);
    }

    // ── Logical ───────────────────────────────────────────
    pub fn emitBoolAnd(self: Ops, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        self.e.mapRef(c.LLVMBuildAnd(self.e.builder, lhs, rhs, "land"));
    }

    pub fn emitBoolOr(self: Ops, bin: BinOp) void {
        const lhs = self.e.resolveRef(bin.lhs);
        const rhs = self.e.resolveRef(bin.rhs);
        self.e.mapRef(c.LLVMBuildOr(self.e.builder, lhs, rhs, "lor"));
    }

    pub fn emitBoolNot(self: Ops, un: UnaryOp) void {
        const operand = self.e.resolveRef(un.operand);
        self.e.mapRef(c.LLVMBuildNot(self.e.builder, operand, "lnot"));
    }

    // ── Memory ────────────────────────────────────────────

    /// The storage word of `ty` when its value is an integer narrower than that
    /// word (a narrow integer, or a payload-free enum over a narrow tag type),
    /// else null.
    fn storageWordType(self: Ops, ty: TypeId) ?c.LLVMTypeRef {
        const layout = self.e.ir_mod.types.wordLayout(ty) orelse return null;
        const bits = self.e.ir_mod.types.typeSizeBytes(ty) * 8;
        if (layout.width == bits) return null;
        return c.LLVMIntTypeInContext(self.e.context, @intCast(bits));
    }

    /// A load of a `ty` from `ptr`. A narrow integer reads its whole storage
    /// word.
    pub fn buildLoad(self: Ops, ty: TypeId, ptr: c.LLVMValueRef, name: [*c]const u8, is_volatile: bool) c.LLVMValueRef {
        if (self.e.isMemoryResident(ty)) {
            const slot = self.e.residentSlot(ty);
            self.e.copyBytes(slot, ptr, self.e.toLLVMType(ty), is_volatile);
            return slot;
        }
        const llvm_ty = self.e.toLLVMType(ty);
        const word_ty = self.storageWordType(ty);
        const load = c.LLVMBuildLoad2(self.e.builder, word_ty orelse llvm_ty, ptr, if (word_ty == null) name else "word");
        if (is_volatile) c.LLVMSetVolatile(load, 1);
        return if (word_ty == null) load else c.LLVMBuildTrunc(self.e.builder, load, llvm_ty, name);
    }

    /// A store of `val`, a `ty`, to `ptr`. A narrow integer writes its whole
    /// storage word zero-extended: a `.high_bit` optional's null is its top
    /// spare bit.
    fn buildStore(self: Ops, ty: TypeId, val: c.LLVMValueRef, ptr: c.LLVMValueRef) c.LLVMValueRef {
        const word_ty = self.storageWordType(ty) orelse return c.LLVMBuildStore(self.e.builder, val, ptr);
        return c.LLVMBuildStore(self.e.builder, c.LLVMBuildZExt(self.e.builder, val, word_ty, "word"), ptr);
    }

    pub fn emitAlloca(self: Ops, allocation: ir_inst.Alloca) void {
        const llvm_ty = self.e.toLLVMType(allocation.ty);
        const result = self.e.buildEntryAlloca(llvm_ty, "alloca");
        if (allocation.alignment > c.LLVMGetAlignment(result))
            c.LLVMSetAlignment(result, @intCast(allocation.alignment));
        self.e.mapRef(result);
    }

    pub fn emitLoad(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const ptr = self.e.resolveRef(un.operand);
        const ptr_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(ptr));
        if (ptr_kind == c.LLVMPointerTypeKind and instruction.ty != .void) {
            self.e.mapRef(self.buildLoad(instruction.ty, ptr, "load", false));
        } else {
            self.e.mapRef(self.e.undefOf(instruction.ty));
        }
    }

    pub fn emitStore(self: Ops, st: Store) void {
        const ptr = self.e.resolveRef(st.ptr);
        const val = self.e.resolveRef(st.val);
        const ptr_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(ptr));
        const val_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(val));
        if (ptr_kind == c.LLVMPointerTypeKind and val_kind != c.LLVMVoidTypeKind) {
            const pointee: ?TypeId = if (self.e.getRefIRType(st.ptr)) |ptr_ir_ty| switch (self.e.ir_mod.types.get(ptr_ir_ty)) {
                .pointer => |p| p.pointee,
                else => null,
            } else null;
            if (self.e.getRefIRType(st.val)) |val_ty| {
                if (self.e.isMemoryResident(val_ty)) {
                    self.e.writeResident(ptr, st.val, val_ty);
                    self.e.advanceRefCounter();
                    return;
                }
            }
            if (pointee) |ty| {
                _ = self.buildStore(ty, val, ptr);
            } else {
                _ = c.LLVMBuildStore(self.e.builder, val, ptr);
            }
        }
        self.e.advanceRefCounter();
    }

    // A volatile access is the ordinary load/store with LLVM's volatile bit
    // set: the optimizer may not elide, duplicate, or fuse it. No ordering is
    // attached — a volatile access is NOT atomic and orders nothing between
    // threads, so the two emitters below never touch LLVMSetOrdering.

    pub fn emitVolatileLoad(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const ptr = self.e.resolveRef(un.operand);
        const ptr_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(ptr));
        if (ptr_kind == c.LLVMPointerTypeKind and instruction.ty != .void) {
            self.e.mapRef(self.buildLoad(instruction.ty, ptr, "volatile_load", true));
        } else {
            self.e.mapRef(self.e.undefOf(instruction.ty));
        }
    }

    pub fn emitVolatileStore(self: Ops, st: Store) void {
        const ptr = self.e.resolveRef(st.ptr);
        var val = self.e.resolveRef(st.val);
        const ptr_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(ptr));
        const val_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(val));
        if (ptr_kind == c.LLVMPointerTypeKind and val_kind != c.LLVMVoidTypeKind) {
            // The access is one store of the intrinsic's `T`, so `val_ty` fixes
            // the width. The address expression may carry a different pointee
            // type — that is the caller's view of the memory, not the access
            // size, and narrowing to it would disagree with the matching load.
            if (self.e.isMemoryResident(st.val_ty)) {
                if (!self.e.undef_refs.contains(st.val.index())) self.e.copyBytes(ptr, val, self.e.toLLVMType(st.val_ty), true);
            } else {
                val = self.e.coerceArg(val, self.e.toLLVMType(st.val_ty));
                c.LLVMSetVolatile(self.buildStore(st.val_ty, val, ptr), 1);
            }
        }
        self.e.advanceRefCounter();
    }

    // The three cursor lifetime ops are calls to LLVM's overloaded va intrinsics,
    // which must be named with their pointer-address-space suffix
    // (`llvm.va_start.p0`); the unsuffixed spelling fails verification. The
    // read is `LLVMBuildVAArg`, which lowers per the target ABI.

    fn vaIntrinsic(self: Ops, name: [*:0]const u8, arity: c_uint) c.LLVMValueRef {
        if (c.LLVMGetNamedFunction(self.e.llvm_module, name)) |f| return f;
        var params = [_]c.LLVMTypeRef{ self.e.cached_ptr, self.e.cached_ptr };
        const fn_ty = c.LLVMFunctionType(self.e.cached_void, &params, arity, 0);
        return c.LLVMAddFunction(self.e.llvm_module, name, fn_ty);
    }

    fn emitVaLifetime(self: Ops, name: [*:0]const u8, operand: Ref) void {
        const cursor = self.e.resolveRef(operand);
        if (c.LLVMGetTypeKind(c.LLVMTypeOf(cursor)) == c.LLVMPointerTypeKind) {
            const f = self.vaIntrinsic(name, 1);
            var args = [_]c.LLVMValueRef{cursor};
            _ = c.LLVMBuildCall2(self.e.builder, c.LLVMGlobalGetValueType(f), f, &args, 1, "");
        }
        self.e.advanceRefCounter();
    }

    pub fn emitVaStart(self: Ops, un: UnaryOp) void {
        self.emitVaLifetime("llvm.va_start.p0", un.operand);
    }

    pub fn emitVaEnd(self: Ops, un: UnaryOp) void {
        self.emitVaLifetime("llvm.va_end.p0", un.operand);
    }

    pub fn emitVaCopy(self: Ops, v: VaCopy) void {
        const dst = self.e.resolveRef(v.dst);
        const src = self.e.resolveRef(v.src);
        if (c.LLVMGetTypeKind(c.LLVMTypeOf(dst)) == c.LLVMPointerTypeKind and
            c.LLVMGetTypeKind(c.LLVMTypeOf(src)) == c.LLVMPointerTypeKind)
        {
            const f = self.vaIntrinsic("llvm.va_copy.p0", 2);
            var args = [_]c.LLVMValueRef{ dst, src };
            _ = c.LLVMBuildCall2(self.e.builder, c.LLVMGlobalGetValueType(f), f, &args, 2, "");
        }
        self.e.advanceRefCounter();
    }

    pub fn emitVaArg(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const cursor = self.e.resolveRef(un.operand);
        const llvm_ty = self.e.toLLVMType(instruction.ty);
        if (c.LLVMGetTypeKind(c.LLVMTypeOf(cursor)) != c.LLVMPointerTypeKind) {
            self.e.mapRef(c.LLVMGetUndef(llvm_ty));
            return;
        }
        if (self.e.abiLowering().isSysVX86_64()) {
            self.e.mapRef(self.emitSysVX86VaArg(cursor, llvm_ty));
            return;
        }
        self.e.mapRef(c.LLVMBuildVAArg(self.e.builder, cursor, llvm_ty, "va_arg"));
    }

    // System V AMD64 `va_list` layout:
    //   struct { u32 gp_offset; u32 fp_offset; ptr overflow_arg_area; ptr reg_save_area; }
    // Lowered explicitly in IR because LLVM's X86 `-O0` `va_arg` lowering reads
    // an uninitialized stack slot when the cursor is a function parameter.
    fn emitSysVX86VaArg(self: Ops, cursor: c.LLVMValueRef, llvm_ty: c.LLVMTypeRef) c.LLVMValueRef {
        const kind = c.LLVMGetTypeKind(llvm_ty);
        const is_fp = kind == c.LLVMFloatTypeKind or kind == c.LLVMDoubleTypeKind;
        const off_byte: u64 = if (is_fp) 4 else 0;
        const max_off: u64 = if (is_fp) 160 else 40;
        const step: u64 = if (is_fp) 16 else 8;

        const cur_bb = c.LLVMGetInsertBlock(self.e.builder);
        const cur_fn = c.LLVMGetBasicBlockParent(cur_bb);
        const reg_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "va.reg");
        const mem_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "va.mem");
        const end_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "va.end");

        var off_idx = [_]c.LLVMValueRef{c.LLVMConstInt(self.e.cached_i64, off_byte, 0)};
        const off_ptr = c.LLVMBuildInBoundsGEP2(self.e.builder, self.e.cached_i8, cursor, &off_idx, 1, "va.offp");
        const cur_off = c.LLVMBuildLoad2(self.e.builder, self.e.cached_i32, off_ptr, "va.off");
        const fits = c.LLVMBuildICmp(self.e.builder, c.LLVMIntULE, cur_off, c.LLVMConstInt(self.e.cached_i32, max_off, 0), "va.fits");
        _ = c.LLVMBuildCondBr(self.e.builder, fits, reg_bb, mem_bb);

        c.LLVMPositionBuilderAtEnd(self.e.builder, reg_bb);
        var rsa_idx = [_]c.LLVMValueRef{c.LLVMConstInt(self.e.cached_i64, 16, 0)};
        const rsa_ptr = c.LLVMBuildInBoundsGEP2(self.e.builder, self.e.cached_i8, cursor, &rsa_idx, 1, "va.rsap");
        const rsa = c.LLVMBuildLoad2(self.e.builder, self.e.cached_ptr, rsa_ptr, "va.rsa");
        const off64 = c.LLVMBuildZExt(self.e.builder, cur_off, self.e.cached_i64, "va.off64");
        var reg_idx = [_]c.LLVMValueRef{off64};
        const reg_addr = c.LLVMBuildInBoundsGEP2(self.e.builder, self.e.cached_i8, rsa, &reg_idx, 1, "va.regaddr");
        const next_off = c.LLVMBuildAdd(self.e.builder, cur_off, c.LLVMConstInt(self.e.cached_i32, step, 0), "va.nextoff");
        _ = c.LLVMBuildStore(self.e.builder, next_off, off_ptr);
        _ = c.LLVMBuildBr(self.e.builder, end_bb);

        c.LLVMPositionBuilderAtEnd(self.e.builder, mem_bb);
        var ovf_idx = [_]c.LLVMValueRef{c.LLVMConstInt(self.e.cached_i64, 8, 0)};
        const ovf_ptr = c.LLVMBuildInBoundsGEP2(self.e.builder, self.e.cached_i8, cursor, &ovf_idx, 1, "va.ovfp");
        const ovf = c.LLVMBuildLoad2(self.e.builder, self.e.cached_ptr, ovf_ptr, "va.ovf");
        var adv_idx = [_]c.LLVMValueRef{c.LLVMConstInt(self.e.cached_i64, 8, 0)};
        const next_ovf = c.LLVMBuildInBoundsGEP2(self.e.builder, self.e.cached_i8, ovf, &adv_idx, 1, "va.nextovf");
        _ = c.LLVMBuildStore(self.e.builder, next_ovf, ovf_ptr);
        _ = c.LLVMBuildBr(self.e.builder, end_bb);

        c.LLVMPositionBuilderAtEnd(self.e.builder, end_bb);
        const phi = c.LLVMBuildPhi(self.e.builder, self.e.cached_ptr, "va.addr");
        var vals = [_]c.LLVMValueRef{ reg_addr, ovf };
        var bbs = [_]c.LLVMBasicBlockRef{ reg_bb, mem_bb };
        c.LLVMAddIncoming(phi, &vals, &bbs, 2);
        return c.LLVMBuildLoad2(self.e.builder, llvm_ty, phi, "va_arg");
    }

    // The C boundary. A `va_list` parameter is one pointer-shaped word on every
    // supported target; what that word HOLDS is the target's shape. Where the
    // list is composite the word addresses it, so the cursor and the parameter
    // are the same pointer. Where the list is one word the parameter IS the
    // list, and the cursor is a slot holding it — the va intrinsics take a
    // pointer TO the list, never the list.

    pub fn emitVaPlace(self: Ops, un: UnaryOp) void {
        const incoming = self.e.resolveRef(un.operand);
        if (self.e.target_config.vaListWords() > 1) {
            self.e.mapRef(incoming);
            return;
        }
        const slot = self.e.buildEntryAlloca(self.e.cached_ptr, "va.place");
        _ = c.LLVMBuildStore(self.e.builder, incoming, slot);
        self.e.mapRef(slot);
    }

    pub fn emitVaPass(self: Ops, un: UnaryOp) void {
        const place = self.e.resolveRef(un.operand);
        if (self.e.target_config.vaListWords() > 1) {
            self.e.mapRef(place);
            return;
        }
        self.e.mapRef(c.LLVMBuildLoad2(self.e.builder, self.e.cached_ptr, place, "va.pass"));
    }

    // ── Atomics ───────────────────────────────────────────
    // Atomic load/store = ordinary LLVMBuildLoad2/Store made atomic via
    // LLVMSetOrdering, with a MANDATORY explicit alignment (the LLVM verifier
    // rejects atomic load/store without it). singleThread stays 0 (cross-thread
    // ordering). The sx ordering tag → LLVM ordering map is explicit (LLVM's
    // enum is non-contiguous), never an identity cast.
    fn llvmOrdering(o: ir_inst.AtomicOrdering) c.LLVMAtomicOrdering {
        return switch (o) {
            .relaxed => c.LLVMAtomicOrderingMonotonic,
            .acquire => c.LLVMAtomicOrderingAcquire,
            .release => c.LLVMAtomicOrderingRelease,
            .acqRel => c.LLVMAtomicOrderingAcquireRelease,
            .seqCst => c.LLVMAtomicOrderingSequentiallyConsistent,
        };
    }

    // The strongest ordering a compare-exchange may give its failure load:
    // LLVM refuses `release` and `acq_rel` there.
    fn failureOrdering(o: ir_inst.AtomicOrdering) c.LLVMAtomicOrdering {
        return switch (o) {
            .relaxed, .release => c.LLVMAtomicOrderingMonotonic,
            .acquire, .acqRel => c.LLVMAtomicOrderingAcquire,
            .seqCst => c.LLVMAtomicOrderingSequentiallyConsistent,
        };
    }

    /// The integer an atomic op on `ty` moves, when it is not `ty` itself: LLVM
    /// refuses an atomic access whose size is not a whole number of bytes. A
    /// narrow integer or tag word moves its storage word, every spare bit
    /// clear, and a `bool` moves its byte.
    fn atomicWordType(self: Ops, ty: TypeId) ?c.LLVMTypeRef {
        if (ty == .bool) return self.e.cached_i8;
        return self.storageWordType(ty);
    }

    pub fn emitAtomicLoad(self: Ops, instruction: *const Inst, a: AtomicLoad) void {
        const ptr = self.e.resolveRef(a.ptr);
        const ptr_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(ptr));
        if (ptr_kind == c.LLVMPointerTypeKind and instruction.ty != .void) {
            const word_ty = self.atomicWordType(instruction.ty);
            const llvm_ty = self.e.toLLVMType(instruction.ty);
            const raw = c.LLVMBuildLoad2(self.e.builder, word_ty orelse llvm_ty, ptr, "atomic_load");
            c.LLVMSetOrdering(raw, llvmOrdering(a.ordering));
            c.LLVMSetAlignment(raw, @intCast(self.e.ir_mod.types.typeSizeBytes(instruction.ty)));
            const result = if (word_ty != null)
                c.LLVMBuildTrunc(self.e.builder, raw, llvm_ty, "atomic_load.value")
            else
                raw;
            self.e.mapRef(result);
        } else {
            self.e.mapRef(self.e.undefOf(instruction.ty));
        }
    }

    // atomicrmw returns the OLD value. The binop comes from the kind; min/max
    // pick signed vs unsigned from val_ty. singleThread stays 0. LLVM gives the
    // op the type's ABI alignment automatically (no explicit SetAlignment needed,
    // unlike plain load/store).
    fn rmwBinOp(kind: ir_inst.RmwKind, is_unsigned: bool) c.LLVMAtomicRMWBinOp {
        return switch (kind) {
            .add => c.LLVMAtomicRMWBinOpAdd,
            .sub => c.LLVMAtomicRMWBinOpSub,
            .@"and" => c.LLVMAtomicRMWBinOpAnd,
            .@"or" => c.LLVMAtomicRMWBinOpOr,
            .xor => c.LLVMAtomicRMWBinOpXor,
            .min => if (is_unsigned) c.LLVMAtomicRMWBinOpUMin else c.LLVMAtomicRMWBinOpMin,
            .max => if (is_unsigned) c.LLVMAtomicRMWBinOpUMax else c.LLVMAtomicRMWBinOpMax,
            .xchg => c.LLVMAtomicRMWBinOpXchg, // swap
        };
    }

    pub fn emitAtomicRmw(self: Ops, instruction: *const Inst, a: AtomicRmw) void {
        const ptr = self.e.resolveRef(a.ptr);
        const val = self.e.resolveRef(a.operand);
        const ptr_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(ptr));
        if (ptr_kind == c.LLVMPointerTypeKind and instruction.ty != .void) {
            const is_unsigned = self.e.ir_mod.types.isUnsignedInt(a.val_ty);
            const word_ty = self.atomicWordType(a.val_ty) orelse {
                self.e.mapRef(c.LLVMBuildAtomicRMW(self.e.builder, rmwBinOp(a.kind, is_unsigned), ptr, val, llvmOrdering(a.ordering), 0));
                return;
            };
            // On zero-extended words, a swap, a bitwise op and an unsigned
            // min or max give a word whose spare bits are clear. An add, a sub
            // and a signed min or max must wrap or compare at the width.
            const on_word = switch (a.kind) {
                .xchg, .@"and", .@"or", .xor => true,
                .min, .max => is_unsigned,
                .add, .sub => false,
            };
            const llvm_ty = self.e.toLLVMType(a.val_ty);
            if (!on_word) return self.e.mapRef(self.emitAtomicRmwLoop(a, ptr, val, llvm_ty, word_ty));
            const word = c.LLVMBuildZExt(self.e.builder, val, word_ty, "rmw.operand");
            const old = c.LLVMBuildAtomicRMW(self.e.builder, rmwBinOp(a.kind, is_unsigned), ptr, word, llvmOrdering(a.ordering), 0);
            self.e.mapRef(c.LLVMBuildTrunc(self.e.builder, old, llvm_ty, "rmw.old"));
        } else {
            self.e.mapRef(self.e.undefOf(instruction.ty));
        }
    }

    /// A read-modify-write of a narrow integer as a compare-exchange loop on
    /// its storage word: the new value is computed at the width of the type,
    /// and the exchange carries the op's ordering. Returns the old value.
    fn emitAtomicRmwLoop(self: Ops, a: AtomicRmw, ptr: c.LLVMValueRef, val: c.LLVMValueRef, llvm_ty: c.LLVMTypeRef, word_ty: c.LLVMTypeRef) c.LLVMValueRef {
        const b = self.e.builder;
        const first = c.LLVMBuildLoad2(b, word_ty, ptr, "rmw.first");
        c.LLVMSetOrdering(first, c.LLVMAtomicOrderingMonotonic);
        c.LLVMSetAlignment(first, @intCast(self.e.ir_mod.types.typeSizeBytes(a.val_ty)));
        const entry_bb = c.LLVMGetInsertBlock(b);
        const cur_fn = c.LLVMGetBasicBlockParent(entry_bb);
        const loop_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "rmw.loop");
        const done_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "rmw.done");
        _ = c.LLVMBuildBr(b, loop_bb);

        c.LLVMPositionBuilderAtEnd(b, loop_bb);
        const word = c.LLVMBuildPhi(b, word_ty, "rmw.word");
        const old = c.LLVMBuildTrunc(b, word, llvm_ty, "rmw.old");
        const new = switch (a.kind) {
            .add => c.LLVMBuildAdd(b, old, val, "rmw.new"),
            .sub => c.LLVMBuildSub(b, old, val, "rmw.new"),
            .min => c.LLVMBuildSelect(b, c.LLVMBuildICmp(b, c.LLVMIntSLT, old, val, "rmw.keep"), old, val, "rmw.new"),
            .max => c.LLVMBuildSelect(b, c.LLVMBuildICmp(b, c.LLVMIntSGT, old, val, "rmw.keep"), old, val, "rmw.new"),
            .xchg, .@"and", .@"or", .xor => unreachable,
        };
        const new_word = c.LLVMBuildZExt(b, new, word_ty, "rmw.new.word");
        const pair = c.LLVMBuildAtomicCmpXchg(b, ptr, word, new_word, llvmOrdering(a.ordering), failureOrdering(a.ordering), 0);
        c.LLVMSetWeak(pair, 1);
        const seen = c.LLVMBuildExtractValue(b, pair, 0, "rmw.seen");
        const swapped = c.LLVMBuildExtractValue(b, pair, 1, "rmw.swapped");
        var incoming_vals = [_]c.LLVMValueRef{ first, seen };
        var incoming_bbs = [_]c.LLVMBasicBlockRef{ entry_bb, loop_bb };
        c.LLVMAddIncoming(word, &incoming_vals, &incoming_bbs, 2);
        _ = c.LLVMBuildCondBr(b, swapped, done_bb, loop_bb);

        c.LLVMPositionBuilderAtEnd(b, done_bb);
        return old;
    }

    // LLVMBuildAtomicCmpXchg returns a `{ T, i1 }` pair: field 0 = the value
    // that was loaded (the ACTUAL current value), field 1 = a `success` i1.
    // sx's `?T` is null on SUCCESS and carries the actual value on failure.
    // singleThread stays 0; `weak` is set via LLVMSetWeak. T is an integer or
    // an optional pointer (recognizer guard), so the optional is never a
    // pointer-word optional.
    pub fn emitAtomicCmpxchg(self: Ops, instruction: *const Inst, a: AtomicCmpxchg) void {
        const ptr = self.e.resolveRef(a.ptr);
        const cmp = self.e.resolveRef(a.cmp);
        const new = self.e.resolveRef(a.new);
        const ptr_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(ptr));
        if (ptr_kind == c.LLVMPointerTypeKind and instruction.ty != .void) {
            const word_ty = self.atomicWordType(a.val_ty);
            const pair = c.LLVMBuildAtomicCmpXchg(
                self.e.builder,
                ptr,
                if (word_ty) |w| c.LLVMBuildZExt(self.e.builder, cmp, w, "cas.cmp") else cmp,
                if (word_ty) |w| c.LLVMBuildZExt(self.e.builder, new, w, "cas.new") else new,
                llvmOrdering(a.success_ordering),
                llvmOrdering(a.failure_ordering),
                0, // singleThread = false
            );
            if (a.weak) c.LLVMSetWeak(pair, 1);
            const actual = if (word_ty != null)
                c.LLVMBuildTrunc(self.e.builder, c.LLVMBuildExtractValue(self.e.builder, pair, 0, "cas.word"), self.e.toLLVMType(a.val_ty), "cas.actual")
            else
                c.LLVMBuildExtractValue(self.e.builder, pair, 0, "cas.actual");
            const success = c.LLVMBuildExtractValue(self.e.builder, pair, 1, "cas.success");
            const opt_ty = self.e.toLLVMType(instruction.ty);
            if (self.optionalShape(instruction.ty) == .high_bit) {
                const null_word = c.LLVMConstInt(opt_ty, self.e.ir_mod.types.optionalNullWord(a.val_ty), 0);
                const word = c.LLVMBuildZExt(self.e.builder, actual, opt_ty, "cas.word");
                return self.e.mapRef(c.LLVMBuildSelect(self.e.builder, success, null_word, word, "cas.opt"));
            }
            const has = c.LLVMBuildXor(self.e.builder, success, c.LLVMConstInt(self.e.cached_i1, 1, 0), "cas.has");
            var result = c.LLVMGetUndef(opt_ty);
            result = c.LLVMBuildInsertValue(self.e.builder, result, actual, 0, "cas.val");
            result = c.LLVMBuildInsertValue(self.e.builder, result, has, 1, "cas.opt");
            self.e.mapRef(result);
        } else {
            self.e.mapRef(self.e.undefOf(instruction.ty));
        }
    }

    // Standalone memory fence — void result, no address. singleThread = 0.
    pub fn emitAtomicFence(self: Ops, a: AtomicFence) void {
        _ = c.LLVMBuildFence(self.e.builder, llvmOrdering(a.ordering), 0, "");
        self.e.advanceRefCounter();
    }

    pub fn emitAtomicStore(self: Ops, a: AtomicStore) void {
        const ptr = self.e.resolveRef(a.ptr);
        var val = self.e.resolveRef(a.val);
        const ptr_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(ptr));
        const val_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(val));
        if (ptr_kind == c.LLVMPointerTypeKind and val_kind != c.LLVMVoidTypeKind) {
            // Coerce the value to the pointer's IR target type, mirroring emitStore.
            if (self.e.getRefIRType(a.ptr)) |ptr_ir_ty| {
                const pointee_info = self.e.ir_mod.types.get(ptr_ir_ty);
                const target_ty: ?c.LLVMTypeRef = switch (pointee_info) {
                    .pointer => |p| self.e.toLLVMType(p.pointee),
                    else => null,
                };
                if (target_ty) |tt| val = self.e.coerceArg(val, tt);
            }
            // Alignment MUST come from the actual stored type — never a fixed
            // fallback (an `.i64`/align-8 default silently over-aligns a sub-8
            // store, which the verifier rejects). Lowering always sets val_ty; a
            // missing one is a compiler bug, so bail loudly rather than guess.
            if (a.val_ty == .void) {
                std.debug.print("error: atomic store missing val_ty (cannot derive alignment)\n", .{});
                self.e.comptime_failed = true;
                self.e.advanceRefCounter();
                return;
            }
            if (self.atomicWordType(a.val_ty)) |word_ty| {
                val = c.LLVMBuildZExt(self.e.builder, val, word_ty, "atomic_store.word");
            }
            const st = c.LLVMBuildStore(self.e.builder, val, ptr);
            c.LLVMSetOrdering(st, llvmOrdering(a.ordering));
            c.LLVMSetAlignment(st, @intCast(self.e.ir_mod.types.typeSizeBytes(a.val_ty)));
        }
        self.e.advanceRefCounter();
    }

    // ── Globals ───────────────────────────────────────────
    pub fn emitGlobalGet(self: Ops, instruction: *const Inst, gid: GlobalId) void {
        const llvm_global = self.e.global_map.get(gid.index()) orelse {
            self.e.mapRef(self.e.undefOf(instruction.ty));
            return;
        };
        self.e.mapRef(self.buildLoad(instruction.ty, llvm_global, "gload", false));
    }

    pub fn emitGlobalAddr(self: Ops, gid: GlobalId) void {
        const llvm_global = self.e.global_map.get(gid.index()) orelse {
            self.e.mapRef(c.LLVMGetUndef(self.e.cached_ptr));
            return;
        };
        // Return the global's address directly (no load)
        self.e.mapRef(llvm_global);
    }

    pub fn emitFuncRef(self: Ops, fid: FuncId) void {
        // Produce a reference to the function as a function pointer value
        if (self.e.func_map.get(@intFromEnum(fid))) |llvm_func| {
            self.e.mapRef(llvm_func);
        } else {
            self.e.mapRef(c.LLVMGetUndef(self.e.cached_ptr));
        }
    }

    pub fn emitGlobalSet(self: Ops, gs: GlobalSet) void {
        const llvm_global = self.e.global_map.get(gs.global.index()) orelse {
            self.e.advanceRefCounter();
            return;
        };
        const global_ty = self.e.ir_mod.globals.items[gs.global.index()].ty;
        if (self.e.isMemoryResident(global_ty)) {
            self.e.writeResident(llvm_global, gs.value, global_ty);
        } else {
            _ = self.buildStore(global_ty, self.e.resolveRef(gs.value), llvm_global);
        }
        self.e.advanceRefCounter();
    }

    // ── Conversions ───────────────────────────────────────
    pub fn emitWiden(self: Ops, conv: Conversion) void {
        const operand = self.e.resolveRef(conv.operand);
        const to_ty = self.e.toLLVMType(conv.to);
        const result = self.e.emitConversion(operand, conv.from, conv.to, to_ty);
        self.e.mapRef(result);
    }

    pub fn emitNarrow(self: Ops, conv: Conversion) void {
        const operand = self.e.resolveRef(conv.operand);
        const to_ty = self.e.toLLVMType(conv.to);
        const result = self.e.emitConversion(operand, conv.from, conv.to, to_ty);
        self.e.mapRef(result);
    }

    pub fn emitBitcast(self: Ops, conv: Conversion) void {
        const operand = self.e.resolveRef(conv.operand);
        const to_ty = self.e.toLLVMType(conv.to);
        // LLVMBuildBitCast doesn't accept ptr↔int on modern
        // LLVM. Dispatch to PtrToInt / IntToPtr when needed —
        // lower.zig emits a `bitcast` IR op for both shapes.
        const from_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(operand));
        const to_kind = c.LLVMGetTypeKind(to_ty);
        if (from_kind == c.LLVMPointerTypeKind and to_kind == c.LLVMIntegerTypeKind) {
            const i64_val = c.LLVMBuildPtrToInt(self.e.builder, operand, self.e.cached_i64, "pti");
            const w = c.LLVMGetIntTypeWidth(to_ty);
            if (w == 64) {
                self.e.mapRef(i64_val);
            } else if (w < 64) {
                self.e.mapRef(c.LLVMBuildTrunc(self.e.builder, i64_val, to_ty, "pti.tr"));
            } else {
                self.e.mapRef(c.LLVMBuildZExt(self.e.builder, i64_val, to_ty, "pti.ext"));
            }
        } else if (from_kind == c.LLVMIntegerTypeKind and to_kind == c.LLVMPointerTypeKind) {
            self.e.mapRef(c.LLVMBuildIntToPtr(self.e.builder, operand, to_ty, "itp"));
        } else if (self.e.ir_mod.types.isPayloadCarryingChannel(conv.to)) {
            self.e.mapRef(self.e.channelRetype(operand, conv.from, conv.to));
        } else if (self.e.ir_mod.types.isPayloadCarryingChannel(conv.from)) {
            self.e.mapRef(self.e.coerceArg(self.e.channelTag(operand, conv.from), to_ty));
        } else {
            self.e.mapRef(c.LLVMBuildBitCast(self.e.builder, operand, to_ty, "bitcast"));
        }
    }

    pub fn emitIntToFloat(self: Ops, conv: Conversion) void {
        const operand = self.e.resolveRef(conv.operand);
        const to_ty = self.e.toLLVMType(conv.to);
        const result = if (self.e.ir_mod.types.integerLaneLayout(conv.from).?.signed)
            c.LLVMBuildSIToFP(self.e.builder, operand, to_ty, "sitofp")
        else
            c.LLVMBuildUIToFP(self.e.builder, operand, to_ty, "uitofp");
        self.e.mapRef(result);
    }

    pub fn emitFloatToInt(self: Ops, conv: Conversion) void {
        const operand = self.e.resolveRef(conv.operand);
        const to_ty = self.e.toLLVMType(conv.to);
        const result = if (self.e.ir_mod.types.integerLaneLayout(conv.to).?.signed)
            c.LLVMBuildFPToSI(self.e.builder, operand, to_ty, "fptosi")
        else
            c.LLVMBuildFPToUI(self.e.builder, operand, to_ty, "fptoui");
        self.e.mapRef(result);
    }

    // ── Pointer ops ───────────────────────────────────────
    pub fn emitAddrOf(self: Ops, un: UnaryOp) void {
        // addr_of returns the pointer directly (the operand is already a ptr from alloca)
        self.e.mapRef(self.e.resolveRef(un.operand));
    }

    pub fn emitDeref(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const ptr = self.e.resolveRef(un.operand);
        self.e.mapRef(self.buildLoad(instruction.ty, ptr, "deref", false));
    }

    // ── Calls ─────────────────────────────────────────────
    pub fn emitObjcMsgSend(self: Ops, instruction: *const Inst, msg: ObjcMsgSend) void {
        const msg_send = self.e.getObjcMsgSendValue();
        // The result crosses as an extern call's does: through `sret`, or
        // in its C-ABI form.
        const raw_ret_ty = self.e.toLLVMType(instruction.ty);
        const uses_sret = self.e.needsByval(instruction.ty, raw_ret_ty, true);
        const ret_ty = if (uses_sret) self.e.cached_void else self.e.abiCoerceParamType(instruction.ty, raw_ret_ty);

        // Slot layout:
        //   uses_sret = false → [recv, sel, args...]
        //   uses_sret = true  → [sret_slot, recv, sel, args...]
        const sret_off: usize = if (uses_sret) 1 else 0;
        const total_params: usize = 2 + msg.args.len + sret_off;
        const param_types = self.e.alloc.alloc(c.LLVMTypeRef, total_params) catch unreachable;
        defer self.e.alloc.free(param_types);
        const call_args = self.e.alloc.alloc(c.LLVMValueRef, total_params) catch unreachable;
        defer self.e.alloc.free(call_args);
        const byval_types = self.e.alloc.alloc(?c.LLVMTypeRef, total_params) catch unreachable;
        defer self.e.alloc.free(byval_types);
        @memset(byval_types, null);

        var sret_slot: c.LLVMValueRef = null;
        if (uses_sret) {
            sret_slot = self.e.residentSlot(instruction.ty);
            param_types[0] = self.e.cached_ptr;
            call_args[0] = sret_slot;
        }

        // recv (typed *void from the IR)
        param_types[sret_off] = self.e.cached_ptr;
        call_args[sret_off] = self.e.coerceArg(self.e.resolveRef(msg.recv), self.e.cached_ptr);
        // sel (loaded SEL — opaque ptr)
        param_types[sret_off + 1] = self.e.cached_ptr;
        call_args[sret_off + 1] = self.e.coerceArg(self.e.resolveRef(msg.sel), self.e.cached_ptr);
        var reg_budget = self.e.abiLowering().initRegBudget(uses_sret);
        reg_budget.takeGp(2);
        // additional args take their IR types, with ABI
        // coercion applied so structs / strings decay the
        // same way they do for any C extern call.
        for (msg.args, 0..) |arg_ref, i| {
            const raw_ty = self.e.argIRTypeOrFail(arg_ref);
            const raw_llvm = self.e.toLLVMType(raw_ty);
            const slot = i + 2 + sret_off;
            const cross = self.e.abiLowering().classifyParam(raw_ty, raw_llvm, true, &reg_budget);
            if (cross == .indirect) {
                param_types[slot] = self.e.cached_ptr;
                call_args[slot] = self.e.materializeByvalArg(self.e.resolveRef(arg_ref), raw_ty);
                byval_types[slot] = raw_llvm;
                continue;
            }
            const coerced_ty = cross.direct;
            param_types[slot] = coerced_ty;
            call_args[slot] = self.e.coerceArg(self.e.resolveRef(arg_ref), coerced_ty);
        }

        const fn_ty = c.LLVMFunctionType(ret_ty, param_types.ptr, @intCast(total_params), 0);
        const call_label: [*:0]const u8 = if (instruction.ty == .void or uses_sret) "" else "objc.msg";
        var result = c.LLVMBuildCall2(self.e.builder, fn_ty, msg_send, call_args.ptr, @intCast(total_params), call_label);
        if (self.e.abiLowering().usesLlvmByvalAttr()) {
            for (byval_types, 0..) |maybe_raw, slot| {
                const raw_ty = maybe_raw orelse continue;
                self.e.markByvalCallArg(result, @intCast(slot + 1), raw_ty);
            }
        }
        if (uses_sret) {
            // Tag the call's arg 0 (sret slot) with the sret
            // attribute so the AArch64 / SysV backends route
            // through the x8 / hidden-pointer convention.
            self.e.markSretArg(result, raw_ret_ty);
            result = self.e.residentPart(sret_slot, instruction.ty);
        } else if (instruction.ty != .void) {
            result = self.e.coerceArg(result, raw_ret_ty);
        }
        // Always mapRef — the IR Ref counter for this
        // instruction advances regardless of return type,
        // so skipping it would misalign every subsequent
        // ref lookup in this function.
        self.e.mapRef(result);
    }

    pub fn emitJniMsgSend(self: Ops, instruction: *const Inst, msg: JniMsgSend) void {
        // JNI vtable indirection:
        //   ifs = *env                                   // JNINativeInterface*
        //   instance:  cls = ifs[GetObjectClass](env, target), or the
        //                    declaring class on the cached path
        //              mid = ifs[GetMethodID](env, cls, name, sig)
        //              ifs[Call<T>Method](env, target, mid, args...)
        //   static:    target IS the jclass — skip GetObjectClass
        //              mid = ifs[GetStaticMethodID](env, target, name, sig)
        //              ifs[CallStatic<T>Method](env, target, mid, args...)
        //   class static: cls = the cached path's GlobalRef, which its miss
        //              takes from the class at class_path
        //              ifs[CallStatic<T>Method](env, cls, mid, args...)
        //   ctor:      cls = the class at class_path
        //              mid = ifs[GetMethodID](env, cls, "<init>", sig)
        //              ifs[NewObject](env, cls, mid, args...) → jobject
        //   nonvirt:   handled below via the class at class_path +
        //              GetMethodID + CallNonvirtual<T>Method.
        // A class at a path is `emitJniClass`'s: FindClass, or the held
        // reference of a class the program defines.
        // The cached path (a dispatch with a cache key) shares one
        // (jclass GlobalRef, jmethodID) pair per
        // (is_static, class_path, name, sig) tuple.
        const call_kind: emit.Jni.CallKind = switch (msg.dispatch) {
            .instance => .instance,
            .static, .class_static => .static,
            .nonvirtual => .nonvirtual,
            .constructor => |class_path| {
                self.e.emitJniConstructor(msg, class_path, instruction.ty);
                return;
            },
        };
        const is_static = call_kind == .static;
        const ret_ty_id = instruction.ty;
        const is_pointer_ret = switch (self.e.ir_mod.types.get(ret_ty_id)) {
            .pointer, .many_pointer => true,
            else => false,
        };
        const call_method_offset: u32 = emit.Jni.callMethodSlot(ret_ty_id, is_pointer_ret, call_kind) orelse {
            self.e.mapRef(self.e.undefOf(instruction.ty));
            return;
        };
        const get_mid_offset: u32 = if (is_static) emit.Jni.GetStaticMethodID else emit.Jni.GetMethodID;

        const env = self.e.resolveRef(msg.env);
        // String literals lower as `{ptr, i64}` slices in sx IR;
        // JNI's `GetMethodID` expects raw C strings, so extract
        // field 0 when the source is a slice.
        const name_ptr = self.e.extractSlicePtr(self.e.resolveRef(msg.name));
        const sig_ptr = self.e.extractSlicePtr(self.e.resolveRef(msg.sig));

        const ifs = c.LLVMBuildLoad2(self.e.builder, self.e.cached_ptr, env, "jni.ifs");
        const chain = emit.JniChain.open(self.e, ifs, env);

        // The class a nonvirtual dispatch binds to: the extra argument
        // `CallNonvirtual<T>Method` takes, and a local reference the chain
        // owns until the call returns.
        var bound_cls: ?c.LLVMValueRef = null;

        // Method-ID resolution. When `name` and `sig` are both
        // string literals the call site participates in slot
        // interning: a shared pair of static globals holds the
        // `jclass` GlobalRef and the `jmethodID`, populated lazily on
        // the first call to any site with the same tuple. Non-literal
        // sites fall back to the per-call `GetObjectClass +
        // GetMethodID` sequence.
        const mid = if (msg.dispatch.cacheKey()) |ck| blk: {
            const pair = self.e.ffiCtors().getOrCreateJniSlots(is_static, ck.class_path, ck.name_str, ck.sig_str);
            const slot_align: c_uint = self.e.ir_mod.types.pointer_size;
            const cached_mid = c.LLVMBuildLoad2(self.e.builder, self.e.cached_ptr, pair.mid_slot, "jni.cached.mid");
            c.LLVMSetOrdering(cached_mid, c.LLVMAtomicOrderingAcquire);
            c.LLVMSetAlignment(cached_mid, slot_align);
            const is_cached = c.LLVMBuildICmp(self.e.builder, c.LLVMIntNE, cached_mid, c.LLVMConstNull(self.e.cached_ptr), "jni.is.cached");

            const cur_fn = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(self.e.builder));
            const miss_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "jni.miss");
            const drop_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "jni.drop");
            const resolve_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "jni.resolve");
            const cont_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "jni.cont");
            const before_bb = c.LLVMGetInsertBlock(self.e.builder);
            _ = c.LLVMBuildCondBr(self.e.builder, is_cached, cont_bb, miss_bb);

            // Miss path:
            //   instance: declaring class → NewGlobalRef → GetMethodID;
            //             GetObjectClass for a `@JniCall`, which names no class
            //   static:   target IS class → NewGlobalRef(target) → GetStaticMethodID
            //   class static: declaring class → NewGlobalRef → GetStaticMethodID
            // The slot serves every receiver of the site, so its method ID
            // comes from the class the method is declared on: one resolved
            // against the first receiver's own class is that class's override,
            // which a receiver of a sibling class is no instance of.
            // Racing missers each build a GlobalRef; the cmpxchg elects the
            // one the slot keeps and the losers delete theirs. The method ID
            // publishes with release once the class is in the slot, so the
            // acquire load above never yields an ID over an unpublished class.
            c.LLVMPositionBuilderAtEnd(self.e.builder, miss_bb);
            const local_cls = switch (msg.dispatch) {
                .static => |s| self.e.resolveRef(s.class),
                .class_static => self.emitJniDeclaringClass(chain, ifs, env, ck.class_path.?),
                .instance => |i| if (ck.class_path) |cp|
                    self.emitJniDeclaringClass(chain, ifs, env, cp)
                else
                    self.emitJniObjectClass(ifs, env, self.e.resolveRef(i.receiver)),
                .nonvirtual, .constructor => unreachable,
            };
            const new_global_ref = self.e.loadJniFn(ifs, emit.Jni.NewGlobalRef, "jni.NewGlobalRef");
            var ngref_params = [_]c.LLVMTypeRef{ self.e.cached_ptr, self.e.cached_ptr };
            const ngref_ty = c.LLVMFunctionType(self.e.cached_ptr, &ngref_params, 2, 0);
            var ngref_args = [_]c.LLVMValueRef{ env, local_cls };
            const global_cls = c.LLVMBuildCall2(self.e.builder, ngref_ty, new_global_ref, &ngref_args, 2, "jni.global.cls");
            // A static site's class operand is the caller's own reference,
            // not one this chain made.
            if (msg.dispatch != .static) self.e.emitJniDeleteLocalRef(ifs, env, local_cls);
            const cls_cas = c.LLVMBuildAtomicCmpXchg(
                self.e.builder,
                pair.cls_slot,
                c.LLVMConstNull(self.e.cached_ptr),
                global_cls,
                c.LLVMAtomicOrderingAcquireRelease,
                c.LLVMAtomicOrderingAcquire,
                0,
            );
            const prior_cls = c.LLVMBuildExtractValue(self.e.builder, cls_cas, 0, "jni.cls.prior");
            const cls_won = c.LLVMBuildExtractValue(self.e.builder, cls_cas, 1, "jni.cls.won");
            const owner_cls = c.LLVMBuildSelect(self.e.builder, cls_won, global_cls, prior_cls, "jni.cls.owner");
            _ = c.LLVMBuildCondBr(self.e.builder, cls_won, resolve_bb, drop_bb);

            c.LLVMPositionBuilderAtEnd(self.e.builder, drop_bb);
            const delete_global_ref = self.e.loadJniFn(ifs, emit.Jni.DeleteGlobalRef, "jni.DeleteGlobalRef");
            var dgref_params = [_]c.LLVMTypeRef{ self.e.cached_ptr, self.e.cached_ptr };
            const dgref_ty = c.LLVMFunctionType(self.e.cached_void, &dgref_params, 2, 0);
            var dgref_args = [_]c.LLVMValueRef{ env, global_cls };
            _ = c.LLVMBuildCall2(self.e.builder, dgref_ty, delete_global_ref, &dgref_args, 2, "");
            _ = c.LLVMBuildBr(self.e.builder, resolve_bb);

            c.LLVMPositionBuilderAtEnd(self.e.builder, resolve_bb);
            const get_mid = self.e.loadJniFn(ifs, get_mid_offset, if (is_static) "jni.GetStaticMethodID" else "jni.GetMethodID");
            var gmid_params = [_]c.LLVMTypeRef{ self.e.cached_ptr, self.e.cached_ptr, self.e.cached_ptr, self.e.cached_ptr };
            const gmid_ty = c.LLVMFunctionType(self.e.cached_ptr, &gmid_params, 4, 0);
            var gmid_args = [_]c.LLVMValueRef{ env, owner_cls, name_ptr, sig_ptr };
            const fresh_mid = c.LLVMBuildCall2(self.e.builder, gmid_ty, get_mid, &gmid_args, 4, "jni.fresh.mid");
            const publish_mid = c.LLVMBuildStore(self.e.builder, fresh_mid, pair.mid_slot);
            c.LLVMSetOrdering(publish_mid, c.LLVMAtomicOrderingRelease);
            c.LLVMSetAlignment(publish_mid, slot_align);
            _ = c.LLVMBuildBr(self.e.builder, cont_bb);

            c.LLVMPositionBuilderAtEnd(self.e.builder, cont_bb);
            const phi = c.LLVMBuildPhi(self.e.builder, self.e.cached_ptr, "jni.mid");
            var phi_vals = [_]c.LLVMValueRef{ cached_mid, fresh_mid };
            var phi_blocks = [_]c.LLVMBasicBlockRef{ before_bb, resolve_bb };
            c.LLVMAddIncoming(phi, &phi_vals, &phi_blocks, 2);
            break :blk phi;
        } else blk: {
            const cls = switch (msg.dispatch) {
                .static => |s| self.e.resolveRef(s.class),
                .nonvirtual => |n| nonvirt_cls: {
                    // `super.method(args)` binds to the parent class, not
                    // to a subclass override: the class at `class_path`,
                    // looked up on every call.
                    const found = self.e.emitJniClass(ifs, env, n.class_path, "jni.parent.path", "jni.parent.cls");
                    chain.require(found, null, "jni.parent.cls.ok");
                    bound_cls = found;
                    break :nonvirt_cls found;
                },
                .instance => |i| self.emitJniObjectClass(ifs, env, self.e.resolveRef(i.receiver)),
                .class_static, .constructor => unreachable,
            };
            const get_mid = self.e.loadJniFn(ifs, get_mid_offset, if (is_static) "jni.GetStaticMethodID" else "jni.GetMethodID");
            var gmid_params = [_]c.LLVMTypeRef{ self.e.cached_ptr, self.e.cached_ptr, self.e.cached_ptr, self.e.cached_ptr };
            const gmid_ty = c.LLVMFunctionType(self.e.cached_ptr, &gmid_params, 4, 0);
            var gmid_args = [_]c.LLVMValueRef{ env, cls, name_ptr, sig_ptr };
            const mid_val = c.LLVMBuildCall2(self.e.builder, gmid_ty, get_mid, &gmid_args, 4, "jni.mid");
            // An instance site's class is the chain's own local reference,
            // and the call needs only the method ID from it.
            if (msg.dispatch == .instance) self.e.emitJniDeleteLocalRef(ifs, env, cls);
            break :blk mid_val;
        };
        chain.require(mid, bound_cls, "jni.mid.ok");

        // The receiver, or a static call's class. A class-static site reads
        // the class its slot pair holds, which is in the slot before any
        // method ID is.
        const target = switch (msg.dispatch) {
            .instance => |i| self.e.resolveRef(i.receiver),
            .static => |s| self.e.resolveRef(s.class),
            .nonvirtual => |n| self.e.resolveRef(n.receiver),
            .class_static => |key| cached_cls: {
                const pair = self.e.ffiCtors().getOrCreateJniSlots(true, key.class_path, key.name_str, key.sig_str);
                const cls = c.LLVMBuildLoad2(self.e.builder, self.e.cached_ptr, pair.cls_slot, "jni.cached.cls");
                c.LLVMSetOrdering(cls, c.LLVMAtomicOrderingAcquire);
                c.LLVMSetAlignment(cls, self.e.ir_mod.types.pointer_size);
                break :cached_cls cls;
            },
            .constructor => unreachable,
        };

        // Call<Type>Method: (JNIEnv*, jobject, jmethodID, args...) -> RetTy.
        // CallNonvirtual<Type>Method takes the class it binds to between the
        // receiver and the method ID.
        const call_fn = self.e.loadJniFn(ifs, call_method_offset, "jni.callfn");
        const raw_ret = self.e.toLLVMType(ret_ty_id);
        const label: [*:0]const u8 = if (ret_ty_id == .void) "" else "jni.ret";
        const result = if (bound_cls) |cls|
            self.e.emitJniInvoke(call_fn, raw_ret, &.{ env, target, cls, mid }, msg.args, label)
        else
            self.e.emitJniInvoke(call_fn, raw_ret, &.{ env, target, mid }, msg.args, label);
        if (bound_cls) |cls| self.e.emitJniDeleteLocalRef(ifs, env, cls);
        self.e.mapRef(chain.close(result, if (ret_ty_id == .void) null else raw_ret));
    }

    /// The class a cached site's method is declared on: a local reference
    /// the chain carries on with only if it resolved.
    fn emitJniDeclaringClass(self: Ops, chain: emit.JniChain, ifs: c.LLVMValueRef, env: c.LLVMValueRef, class_path: []const u8) c.LLVMValueRef {
        const found = self.e.emitJniClass(ifs, env, class_path, "jni.decl.path", "jni.decl.cls");
        chain.require(found, null, "jni.decl.cls.ok");
        return found;
    }

    /// `GetObjectClass` on a receiver: a local reference to its own class.
    fn emitJniObjectClass(self: Ops, ifs: c.LLVMValueRef, env: c.LLVMValueRef, obj: c.LLVMValueRef) c.LLVMValueRef {
        const get_obj_cls = self.e.loadJniFn(ifs, emit.Jni.GetObjectClass, "jni.GetObjectClass");
        var gocls_params = [_]c.LLVMTypeRef{ self.e.cached_ptr, self.e.cached_ptr };
        const gocls_ty = c.LLVMFunctionType(self.e.cached_ptr, &gocls_params, 2, 0);
        var gocls_args = [_]c.LLVMValueRef{ env, obj };
        return c.LLVMBuildCall2(self.e.builder, gocls_ty, get_obj_cls, &gocls_args, 2, "jni.cls");
    }

    /// Inline assembly — the port of Zig's `airAssembly`. Builds the LLVM
    /// constraint string, rewrites the `%[name]` template, then
    /// `LLVMGetInlineAsm` + `LLVMBuildCall2`. The combined LLVM return covers
    /// the DIRECT outputs: void for none, the scalar for one, a struct for N
    /// (sx's tuple representation).
    pub fn emitInlineAsm(self: Ops, instruction: *const Inst, a: InlineAsm) void {
        const e = self.e;
        const alloc = e.alloc;

        var n_inputs: usize = 0;
        var n_rw: usize = 0;
        var n_indirect: usize = 0;
        for (a.operands) |op| {
            if (op.role == .input) n_inputs += 1;
            if (op.role == .out_place and asmIsReadWrite(e, op)) n_rw += 1;
            if (op.role == .out_place and asmIsIndirect(e, op)) n_indirect += 1;
        }
        // Arg layout — MUST match the arg-consuming constraint order. Indirect
        // (`=*m`) outputs sit in the OUTPUT section (their pointer is an arg, no
        // return slot), so they come first; then regular inputs; then read-write
        // (`+`) tied-input seeds (appended last). Direct outputs consume no arg.
        //   [indirect output pointers] ++ [inputs] ++ [read-write seeds]
        const n_args = n_indirect + n_inputs + n_rw;

        // Combined LLVM return type: the DIRECT outputs only (out_value +
        // write-through / read-write out_place), source order. An indirect
        // (`=*m`) output does NOT return a value — the asm writes through its
        // pointer arg — so it is excluded here. 0 → void, 1 → scalar, N → struct.
        var out_llvm: std.ArrayList(c.LLVMTypeRef) = .empty;
        defer out_llvm.deinit(alloc);
        for (a.operands) |op| {
            if (op.role == .input) continue;
            if (asmIsIndirect(e, op)) continue;
            out_llvm.append(alloc, e.toLLVMType(op.out_ty)) catch unreachable;
        }
        const n_out = out_llvm.items.len;
        const ret_ty: c.LLVMTypeRef = switch (n_out) {
            0 => e.cached_void,
            1 => out_llvm.items[0],
            else => c.LLVMStructTypeInContext(e.context, out_llvm.items.ptr, @intCast(n_out), 0),
        };

        // One LLVM call param per input operand (source order), then one per
        // read-write seed (source order) — the arg order MUST match the input
        // constraint order (regular inputs, then tied inputs; see below).
        const param_types = alloc.alloc(c.LLVMTypeRef, n_args) catch unreachable;
        defer alloc.free(param_types);
        const call_args = alloc.alloc(c.LLVMValueRef, n_args) catch unreachable;
        defer alloc.free(call_args);
        {
            var i: usize = 0;
            // Indirect-memory output pointers (source order): the place address,
            // through which the asm writes. Passed as an opaque `ptr`; the
            // pointee type is carried by an `elementtype` attribute added after
            // the call. No return slot.
            for (a.operands) |op| {
                if (op.role != .out_place or !asmIsIndirect(e, op)) continue;
                param_types[i] = e.cached_ptr;
                call_args[i] = e.resolveRef(op.operand);
                i += 1;
            }
            for (a.operands) |op| {
                if (op.role != .input) continue;
                // Symbol operand (`"s"`): a function/global passed as a
                // compile-time constant (its address) — pass the value with its
                // OWN llvm type and NO coercion, so the template's `${N}` emits
                // the platform-mangled symbol (a direct `bl _sym`). Coercing to
                // a register int (the path below) mistypes it (a function value
                // resolves to `ptr`) and fails the LLVM verifier.
                if (asmIsSymbol(e, op)) {
                    const v = e.resolveRef(op.operand);
                    param_types[i] = c.LLVMTypeOf(v);
                    call_args[i] = v;
                    i += 1;
                    continue;
                }
                const raw_ty = e.argIRTypeOrFail(op.operand);
                const llvm_ty = e.toLLVMType(raw_ty);
                param_types[i] = llvm_ty;
                call_args[i] = e.coerceArg(e.resolveRef(op.operand), llvm_ty);
                i += 1;
            }
            // Read-write seeds: load each `+` place's current value (op.operand
            // is its address) and pass it as the tied input's arg.
            for (a.operands) |op| {
                if (op.role != .out_place or !asmIsReadWrite(e, op)) continue;
                const llvm_ty = e.toLLVMType(op.out_ty);
                param_types[i] = llvm_ty;
                call_args[i] = c.LLVMBuildLoad2(e.builder, llvm_ty, e.resolveRef(op.operand), "asm.rw.seed");
                i += 1;
            }
        }

        // ── Constraint string: outputs first, then inputs, then ~{clobber}. ──
        var cons: std.ArrayList(u8) = .empty;
        defer cons.deinit(alloc);
        self.appendAsmConstraints(&cons, a, false); // outputs (out_value / out_place)
        self.appendAsmConstraints(&cons, a, true); // inputs
        // Tied inputs for read-write (`+`) place outputs: each references the
        // LLVM index of the output it ties to (outputs are numbered first, in
        // source order). Appended AFTER the regular inputs so existing operand
        // indices (`%[name]` → `${N}`) are undisturbed.
        {
            var out_idx: usize = 0;
            for (a.operands) |op| {
                if (op.role == .input) continue; // not an output — doesn't advance out_idx
                if (op.role == .out_place and asmIsReadWrite(e, op)) {
                    if (cons.items.len != 0) cons.append(alloc, ',') catch unreachable;
                    var buf: [16]u8 = undefined;
                    const ds = std.fmt.bufPrint(&buf, "{d}", .{out_idx}) catch unreachable;
                    cons.appendSlice(alloc, ds) catch unreachable;
                }
                out_idx += 1;
            }
        }
        for (a.clobbers) |cl| {
            if (cons.items.len != 0) cons.append(alloc, ',') catch unreachable;
            cons.appendSlice(alloc, "~{") catch unreachable;
            cons.appendSlice(alloc, e.ir_mod.types.getString(cl)) catch unreachable;
            cons.append(alloc, '}') catch unreachable;
        }

        // ── Template rewrite: %[name]->${N}, %%->%, $->$$, %=->${:uid}. ──
        var rendered: std.ArrayList(u8) = .empty;
        defer rendered.deinit(alloc);
        self.renderAsmTemplate(&rendered, a);

        const fn_ty = c.LLVMFunctionType(ret_ty, param_types.ptr, @intCast(n_args), 0);
        const asm_val = c.LLVMGetInlineAsm(
            fn_ty,
            rendered.items.ptr,
            rendered.items.len,
            cons.items.ptr,
            cons.items.len,
            @intFromBool(a.has_side_effects),
            0, // IsAlignStack
            c.LLVMInlineAsmDialectATT,
            0, // CanThrow
        );
        const label: [*:0]const u8 = if (n_out == 0) "" else "asm";
        const raw_result = c.LLVMBuildCall2(e.builder, fn_ty, asm_val, call_args.ptr, @intCast(n_args), label);

        // Indirect (`=*m`) output args are opaque pointers — LLVM (opaque-pointer
        // era) requires an `elementtype(T)` attribute naming the pointee on each.
        // They occupy arg slots 0..n_indirect-1 (call-site attr index is 1-based).
        if (n_indirect != 0) {
            const et_kind = c.LLVMGetEnumAttributeKindForName("elementtype", 11);
            var j: usize = 0;
            for (a.operands) |op| {
                if (op.role != .out_place or !asmIsIndirect(e, op)) continue;
                const et_attr = c.LLVMCreateTypeAttribute(e.context, et_kind, e.toLLVMType(op.out_ty));
                const idx: c.LLVMAttributeIndex = @bitCast(@as(i32, @intCast(j + 1)));
                c.LLVMAddCallSiteAttribute(raw_result, idx, et_attr);
                j += 1;
            }
        }

        // Fast path — no write-through outputs: every output is a value output,
        // so the asm's return (void / scalar / `{T…}` struct) IS the sx result
        // (the struct already matches sx's tuple representation). No split.
        var has_place = false;
        for (a.operands) |op| {
            if (op.role == .out_place) has_place = true;
        }
        if (!has_place) {
            e.mapRef(raw_result);
            return;
        }

        // ── Mixed/place outputs (source order): out_place → `store` the slot
        // through its address; out_value → collect, then rebuild the sx result
        // (0 → void/place-only call · 1 → that value · N → tuple `insertvalue`). ──
        var value_vals: std.ArrayList(c.LLVMValueRef) = .empty;
        defer value_vals.deinit(alloc);
        var slot: c_uint = 0;
        for (a.operands) |op| {
            if (op.role == .input) continue;
            // Indirect (`=*m`) outputs have no return slot — the asm already
            // wrote through their pointer arg. Skip (no extract, no store-back).
            if (asmIsIndirect(e, op)) continue;
            const v = if (n_out == 1) raw_result else c.LLVMBuildExtractValue(e.builder, raw_result, slot, "asm.out");
            slot += 1;
            if (op.role == .out_place) {
                _ = c.LLVMBuildStore(e.builder, v, e.resolveRef(op.operand));
            } else {
                value_vals.append(alloc, v) catch unreachable;
            }
        }

        const result: c.LLVMValueRef = blk: {
            if (value_vals.items.len == 0) break :blk raw_result;
            if (value_vals.items.len == 1) break :blk value_vals.items[0];
            const tuple_ty = e.toLLVMType(instruction.ty);
            var agg = c.LLVMGetUndef(tuple_ty);
            for (value_vals.items, 0..) |v, j| {
                agg = c.LLVMBuildInsertValue(e.builder, agg, v, @intCast(j), "asm.tup");
            }
            break :blk agg;
        };
        // Always mapRef — the IR Ref counter advances regardless of result type.
        e.mapRef(result);
    }

    /// Append the constraint fragments for one role group (outputs or inputs),
    /// comma-separated, with each operand's `,` rewritten to LLVM's `|`
    /// (alternative-constraint separator). Mirrors `FuncGen.airAssembly`.
    fn appendAsmConstraints(self: Ops, cons: *std.ArrayList(u8), a: InlineAsm, inputs: bool) void {
        const e = self.e;
        const alloc = e.alloc;
        for (a.operands) |op| {
            const is_input = op.role == .input;
            if (is_input != inputs) continue;
            if (cons.items.len != 0) cons.append(alloc, ',') catch unreachable;
            var body = e.ir_mod.types.getString(op.constraint);
            // Read-write (`+`) place outputs lower to an LLVM output `=` plus a
            // tied input (appended separately). LLVM has no `+`, so emit `=` for
            // the output half here.
            if (!is_input and body.len > 0 and body[0] == '+') {
                cons.append(alloc, '=') catch unreachable;
                body = body[1..];
            }
            for (body) |ch| cons.append(alloc, if (ch == ',') '|' else ch) catch unreachable;
        }
    }

    /// True if `op` is a read-write (`+`) place output — its constraint begins
    /// with `+`. Such operands emit an LLVM output `=` plus a tied input seeded
    /// with the place's loaded value.
    fn asmIsReadWrite(e: *LLVMEmitter, op: InlineAsm.AsmOperand) bool {
        const s = e.ir_mod.types.getString(op.constraint);
        return s.len > 0 and s[0] == '+';
    }

    /// True if `op` is an indirect-memory (`=*m`) place output — its constraint
    /// contains `*`. The place address is passed as an opaque pointer arg (with
    /// an `elementtype` attribute) and the asm writes through it; no return slot.
    fn asmIsIndirect(e: *LLVMEmitter, op: InlineAsm.AsmOperand) bool {
        const s = e.ir_mod.types.getString(op.constraint);
        return std.mem.indexOfScalar(u8, s, '*') != null;
    }

    /// True if `op` is a symbol operand — constraint `"s"`. The operand is a
    /// function/global passed as a compile-time constant (its address); the
    /// template's `${N}` emits the platform-mangled symbol name, so a direct
    /// `bl %[fn]` / `call %[fn]` branches straight to it.
    fn asmIsSymbol(e: *LLVMEmitter, op: InlineAsm.AsmOperand) bool {
        const s = e.ir_mod.types.getString(op.constraint);
        return std.mem.eql(u8, s, "s");
    }

    /// The positional index of a named operand in the LLVM operand list
    /// (outputs first, then inputs) — the `N` in `%[name]` → `${N}`. Lowering
    /// guarantees every `%[name]` names an operand, so callers can assume a hit.
    fn asmOperandIndex(self: Ops, a: InlineAsm, name: []const u8) ?usize {
        const e = self.e;
        var idx: usize = 0;
        for ([_]bool{ false, true }) |inputs| {
            for (a.operands) |op| {
                const is_input = op.role == .input;
                if (is_input != inputs) continue;
                if (op.name != .empty and std.mem.eql(u8, e.ir_mod.types.getString(op.name), name)) return idx;
                idx += 1;
            }
        }
        return null;
    }

    /// True if the operand named `name` (effective name) is a symbol operand.
    /// Drives the auto-`:c` injection in `renderAsmTemplate` so `%[fn]` is
    /// portable across targets.
    fn asmNamedIsSymbol(self: Ops, a: InlineAsm, name: []const u8) bool {
        const e = self.e;
        for (a.operands) |op| {
            if (op.name != .empty and std.mem.eql(u8, e.ir_mod.types.getString(op.name), name) and asmIsSymbol(e, op)) return true;
        }
        return false;
    }

    /// Rewrite the asm template into LLVM form. State machine over the bytes:
    /// `$`→`$$`, `%%`→`%`, `%=`→`${:uid}`, `%[name]`→`${N}`, `%[name:mod]`→
    /// `${N:mod}`. Port of `FuncGen.zig`'s template rewriter.
    fn renderAsmTemplate(self: Ops, out: *std.ArrayList(u8), a: InlineAsm) void {
        const e = self.e;
        const alloc = e.alloc;
        const tmpl = e.ir_mod.types.getString(a.template);
        var i: usize = 0;
        while (i < tmpl.len) {
            const ch = tmpl[i];
            if (ch == '$') {
                out.appendSlice(alloc, "$$") catch unreachable;
                i += 1;
                continue;
            }
            if (ch == '%' and i + 1 < tmpl.len) {
                const nxt = tmpl[i + 1];
                if (nxt == '%') {
                    out.append(alloc, '%') catch unreachable;
                    i += 2;
                    continue;
                }
                if (nxt == '=') {
                    out.appendSlice(alloc, "${:uid}") catch unreachable;
                    i += 2;
                    continue;
                }
                if (nxt == '[') {
                    const close = std.mem.indexOfScalarPos(u8, tmpl, i + 2, ']').?; // lowering validated
                    var name = tmpl[i + 2 .. close];
                    var modifier: ?[]const u8 = null;
                    if (std.mem.indexOfScalar(u8, name, ':')) |colon| {
                        modifier = name[colon + 1 ..];
                        name = name[0..colon];
                    }
                    const idx = self.asmOperandIndex(a, name).?; // lowering validated
                    var buf: [16]u8 = undefined;
                    const ds = std.fmt.bufPrint(&buf, "{d}", .{idx}) catch unreachable;
                    out.appendSlice(alloc, "${") catch unreachable;
                    out.appendSlice(alloc, ds) catch unreachable;
                    if (modifier) |m| {
                        out.append(alloc, ':') catch unreachable;
                        out.appendSlice(alloc, m) catch unreachable;
                    } else if (self.asmNamedIsSymbol(a, name)) {
                        // A symbol operand referenced without an explicit
                        // modifier: inject `:c` (bare constant — no punctuation)
                        // so a direct `bl`/`call %[fn]` emits the plain symbol on
                        // EVERY target. Without it x86 prints `$sym` (a bad call
                        // target); aarch64 is unaffected. Keeps the template
                        // portable — the user never writes a per-arch `:P`/`:c`.
                        out.appendSlice(alloc, ":c") catch unreachable;
                    }
                    out.append(alloc, '}') catch unreachable;
                    i = close + 1;
                    continue;
                }
            }
            out.append(alloc, ch) catch unreachable;
            i += 1;
        }
    }

    /// A call of the LLVM intrinsic `name` through an internal wrapper whose
    /// `"target-features"` enable `requires`: a caller proven by `@cpu.has`
    /// alone has none of them. Argument `i` with bit `i` of `imm_mask` is an
    /// immediate, a constant inside the wrapper. An operand or a result that
    /// holds a vector wider than `baseline_vector_bytes` crosses the call in
    /// memory, because the wrapper's vector registers are not the caller's.
    pub fn emitLlvmIntrinsic(self: Ops, name: []const u8, args: []const Ref, requires: []const u16, imm_mask: u64) void {
        const e = self.e;
        const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
        const fn_ty = c.LLVMIntrinsicGetType(e.context, id, null, 0);
        const ret_ty = c.LLVMGetReturnType(fn_ty);
        const is_void = c.LLVMGetTypeKind(ret_ty) == c.LLVMVoidTypeKind;
        const wide_ret = !is_void and e.llvmHoldsWideVector(ret_ty);
        const values = e.alloc.alloc(c.LLVMValueRef, args.len) catch unreachable;
        defer e.alloc.free(values);
        for (args, values) |arg, *v| v.* = e.resolveRef(arg);

        var wrapper_name: std.ArrayList(u8) = .empty;
        defer wrapper_name.deinit(e.alloc);
        wrapper_name.print(e.alloc, "__sx_intrinsic.{s}", .{name}) catch unreachable;
        var passed: std.ArrayList(c.LLVMValueRef) = .empty;
        defer passed.deinit(e.alloc);
        var passed_tys: std.ArrayList(c.LLVMTypeRef) = .empty;
        defer passed_tys.deinit(e.alloc);
        const out_slot: ?c.LLVMValueRef = if (wide_ret) e.buildEntryAlloca(ret_ty, "mem") else null;
        if (out_slot) |slot| {
            passed.append(e.alloc, slot) catch unreachable;
            passed_tys.append(e.alloc, e.cached_ptr) catch unreachable;
        }
        for (values, 0..) |v, i| {
            if (imm_mask >> @intCast(i) & 1 == 1) {
                wrapper_name.print(e.alloc, ".{d}_{d}", .{ i, c.LLVMConstIntGetZExtValue(v) }) catch unreachable;
            } else if (e.llvmHoldsWideVector(c.LLVMTypeOf(v))) {
                const slot = e.buildEntryAlloca(c.LLVMTypeOf(v), "mem");
                _ = c.LLVMBuildStore(e.builder, v, slot);
                passed.append(e.alloc, slot) catch unreachable;
                passed_tys.append(e.alloc, e.cached_ptr) catch unreachable;
            } else {
                passed.append(e.alloc, v) catch unreachable;
                passed_tys.append(e.alloc, c.LLVMTypeOf(v)) catch unreachable;
            }
        }
        wrapper_name.append(e.alloc, 0) catch unreachable;
        const wrapper_ret = if (wide_ret) c.LLVMVoidTypeInContext(e.context) else ret_ty;
        const wrapper_ty = c.LLVMFunctionType(wrapper_ret, passed_tys.items.ptr, @intCast(passed_tys.items.len), 0);
        const wrapper_z: [*:0]const u8 = @ptrCast(wrapper_name.items.ptr);
        const wrapper = c.LLVMGetNamedFunction(e.llvm_module, wrapper_z) orelse blk: {
            const w = c.LLVMAddFunction(e.llvm_module, wrapper_z, wrapper_ty);
            c.LLVMSetLinkage(w, c.LLVMInternalLinkage);
            const fn_attr: c.LLVMAttributeIndex = @bitCast(@as(i32, -1));
            const nounwind = c.LLVMGetEnumAttributeKindForName("nounwind", 8);
            c.LLVMAddAttributeAtIndex(w, fn_attr, c.LLVMCreateEnumAttribute(e.context, nounwind, 0));
            if (requires.len > 0) {
                const features = e.enabledTargetFeatures(requires);
                defer e.alloc.free(features);
                const key = "target-features";
                c.LLVMAddAttributeAtIndex(w, fn_attr, c.LLVMCreateStringAttribute(e.context, key.ptr, key.len, features.ptr, @intCast(features.len)));
            }
            const saved_block = c.LLVMGetInsertBlock(e.builder);
            defer c.LLVMPositionBuilderAtEnd(e.builder, saved_block);
            const entry = c.LLVMAppendBasicBlockInContext(e.context, w, "entry");
            c.LLVMPositionBuilderAtEnd(e.builder, entry);
            const inner = e.alloc.alloc(c.LLVMValueRef, values.len) catch unreachable;
            defer e.alloc.free(inner);
            var next: c_uint = if (wide_ret) 1 else 0;
            for (values, inner, 0..) |v, *slot, i| {
                if (imm_mask >> @intCast(i) & 1 == 1) {
                    slot.* = v;
                    continue;
                }
                const param = c.LLVMGetParam(w, next);
                next += 1;
                const ty = c.LLVMTypeOf(v);
                slot.* = if (e.llvmHoldsWideVector(ty)) c.LLVMBuildLoad2(e.builder, ty, param, "") else param;
            }
            const decl = c.LLVMGetIntrinsicDeclaration(e.llvm_module, id, null, 0);
            const result = c.LLVMBuildCall2(e.builder, fn_ty, decl, inner.ptr, @intCast(inner.len), "");
            if (wide_ret) {
                _ = c.LLVMBuildStore(e.builder, result, c.LLVMGetParam(w, 0));
                _ = c.LLVMBuildRetVoid(e.builder);
            } else if (is_void) {
                _ = c.LLVMBuildRetVoid(e.builder);
            } else {
                _ = c.LLVMBuildRet(e.builder, result);
            }
            break :blk w;
        };
        const call = c.LLVMBuildCall2(e.builder, wrapper_ty, wrapper, passed.items.ptr, @intCast(passed.items.len), if (is_void or wide_ret) "" else "intrinsic");
        e.mapRef(if (out_slot) |slot| c.LLVMBuildLoad2(e.builder, ret_ty, slot, "intrinsic") else call);
    }

    pub fn emitCallLlvmIntrinsic(self: Ops, call_op: ir_inst.CallLlvmIntrinsic) void {
        const callee = &self.e.ir_mod.functions.items[call_op.callee.index()];
        self.emitLlvmIntrinsic(self.e.ir_mod.types.getString(callee.llvm_intrinsic.?), call_op.args, callee.cpu_features, callee.llvm_imm_mask);
    }

    pub fn emitCall(self: Ops, instruction: *const Inst, call_op: Call) void {
        // Evaluate comptime functions at compile time
        const callee_func = &self.e.ir_mod.functions.items[call_op.callee.index()];
        if (callee_func.llvm_intrinsic) |name| return self.emitLlvmIntrinsic(self.e.ir_mod.types.getString(name), call_op.args, callee_func.cpu_features, callee_func.llvm_imm_mask);

        // Welded `compiler`-library functions are comptime-only — they have no
        // runtime symbol (the comptime interp dispatches them to a Zig handler).
        // A welded call inside a RUNTIME function is illegal; surface a clean
        // build-gating error instead of an undefined-symbol link failure. A
        // welded call inside a COMPTIME function (a `@run` / `::` initializer
        // wrapper, `is_comptime`) is fine — that body is interp-evaluated and its
        // LLVM emission is dead, so skip the gate there.
        const enclosing = &self.e.ir_mod.functions.items[self.e.current_func_idx];
        if (callee_func.intrinsic != null and !enclosing.isComptimeOnly()) {
            const fname = self.e.ir_mod.types.getString(callee_func.name);
            std.debug.print("error: '{s}' runs only at compile time — it cannot be called from the runtime call graph (use it inside @run or a comptime '::')\n", .{fname});
            self.reportRuntimePath(fname);
            self.e.comptime_failed = true;
            self.e.mapRef(self.e.undefOf(instruction.ty));
            return;
        }
        // A comptime-only callee (compiler-API or compiler-domain) reached here from
        // a COMPTIME (dead) body — the enclosing `@run`/`::` wrapper whose LLVM is
        // never executed. Such a function has no runtime symbol, so emit `undef`
        // instead of a real `call` (which would leave an undefined reference for the
        // AOT linker). The comptime VALUE is produced by the VM, not this dead
        // body.
        if (callee_func.intrinsic != null) {
            self.e.mapRef(self.e.undefOf(instruction.ty));
            return;
        }

        if (callee_func.comptime_role == .run_wrapper and !enclosing.isComptimeOnly()) {
            // Inline comptime-call fold: a body-local `@run expr` lowers to a
            // `call` of its `run_wrapper` `__ct` function. That wrapper is
            // comptime-ONLY — it must NEVER survive as a runtime call (its body
            // may read `---` storage / depend on comptime-only state). Evaluate
            // it on the VM (the sole evaluator). A `type_builder` called from
            // runtime (`through(*v)` when `through` returns `Type`) is not an
            // `@run` and is not folded here.
            //
            // GATE on `!enclosing.isComptimeOnly()`: only a call reached from a REAL
            // runtime body (e.g. `main`) is an actual `@run` fold site. An
            // `is_comptime` callee that appears INSIDE another comptime wrapper's
            // body (`makeEnum` / `declare` / `define` called from a `__ctype`
            // type-fn wrapper) is DEAD LLVM — never executed — and the VM
            // evaluates the whole wrapper itself; standalone-folding such a nested
            // call would mis-`tryEval` it (wrong arg count) and emit a spurious
            // failure. Leave those to the normal (dead) call path.
            //
            // For the live `@run` fold the VM result is the program's value —
            // the same `valueToLLVMConst` path a GLOBAL `@run` uses. A BAIL
            // (`tryEval` null) or a value that cannot be serialized is a
            // comptime-init FAILURE. There is no runtime-call consolation.
            const fname = if (callee_func.comptime_display_name) |dn|
                self.e.ir_mod.types.getString(dn)
            else
                self.e.ir_mod.types.getString(callee_func.name);
            const evaluation = comptime_vm.tryEval(self.e.alloc, self.e.ir_mod, call_op.callee, self.e.build_config, self.e.import_sources, null, .{});
            defer evaluation.destroy();
            if (evaluation.completed()) |result| {
                if (self.e.checkComptimeFailable(evaluation, result, callee_func.ret, fname) == null) {
                    self.e.mapRef(self.e.undefOf(instruction.ty));
                    return;
                }
                self.e.mapRef(self.e.constantOf(instruction.ty, self.e.valueToLLVMConst(result, instruction.ty, fname)));
                return;
            }
            self.e.reportComptimeFailure(
                evaluation,
                "comptime init of '{s}' failed: {s}",
                .{ fname, comptime_vm.last_bail_reason orelse "<unknown>" },
            );
            self.e.comptime_failed = true;
            self.e.mapRef(self.e.undefOf(instruction.ty));
            return;
        }
        const callee = self.e.func_map.get(call_op.callee.index()) orelse {
            self.e.mapRef(self.e.undefOf(instruction.ty));
            return;
        };
        const callee_abi = self.e.cAbiOf(callee_func.call_conv, callee_func.is_extern);
        const callee_needs_c_abi = callee_abi != null;
        const callee_raw_ret = self.e.toLLVMType(callee_func.ret);
        const callee_uses_sret = !std.mem.eql(u8, self.e.ir_mod.types.getString(callee_func.name), "main") and
            self.e.returnsThroughSret(callee_func.ret, callee_abi, callee_func.is_extern);

        // An argument of a `void` param passes nothing. `param_tys[j]` is the
        // IR type of the param passed argument j fills, null past the params.
        const passed_refs = self.e.alloc.alloc(Ref, call_op.args.len) catch unreachable;
        defer self.e.alloc.free(passed_refs);
        const param_tys = self.e.alloc.alloc(?TypeId, call_op.args.len) catch unreachable;
        defer self.e.alloc.free(param_tys);
        var passed: usize = 0;
        for (call_op.args, 0..) |arg_ref, i| {
            const param_ty: ?TypeId = if (i < callee_func.params.len) callee_func.params[i].ty else null;
            if (param_ty == .void) continue;
            passed_refs[passed] = arg_ref;
            param_tys[passed] = param_ty;
            passed += 1;
        }

        // When the callee uses sret, prepend an alloca for the result.
        // Index alignment: actual_args[0] = sret_slot; actual_args[j+1] = passed arg j.
        const sret_off: usize = if (callee_uses_sret) 1 else 0;
        const total_args = passed + sret_off;
        const args = self.e.alloc.alloc(c.LLVMValueRef, total_args) catch unreachable;
        defer self.e.alloc.free(args);
        const byval_types = self.e.alloc.alloc(?c.LLVMTypeRef, total_args) catch unreachable;
        defer self.e.alloc.free(byval_types);
        @memset(byval_types, null);
        var sret_slot: c.LLVMValueRef = null;
        if (callee_uses_sret) {
            sret_slot = self.e.residentSlot(callee_func.ret);
            args[0] = sret_slot;
        }
        for (passed_refs[0..passed], 0..) |arg_ref, j| {
            args[j + sret_off] = self.e.resolveRef(arg_ref);
        }
        const arg_count: c_uint = @intCast(total_args);

        // Get the function type from LLVM and coerce arguments
        const fn_ty = c.LLVMGlobalGetValueType(callee);
        const param_count = c.LLVMCountParamTypes(fn_ty);
        if (param_count > 0) {
            const param_types = self.e.alloc.alloc(c.LLVMTypeRef, param_count) catch unreachable;
            defer self.e.alloc.free(param_types);
            c.LLVMGetParamTypes(fn_ty, param_types.ptr);
            var reg_budget = self.e.abiLowering().initRegBudget(callee_uses_sret);
            for (0..@min(args.len, param_count)) |j| {
                // The sret slot is already a properly-typed pointer; skip coercion.
                if (callee_uses_sret and j == 0) continue;
                // Materialize byval args before coercion so we pass a ptr instead of the struct value.
                if (callee_abi) |abi| if (param_tys[j - sret_off]) |ir_ty| {
                    const raw_struct = self.e.toLLVMType(ir_ty);
                    const cross = abi.classifyParam(ir_ty, raw_struct, callee_func.is_extern, &reg_budget);
                    if (cross == .indirect) {
                        args[j] = self.e.materializeByvalArg(args[j], ir_ty);
                        byval_types[j] = raw_struct;
                        continue;
                    }
                };
                if (!callee_needs_c_abi) if (param_tys[j - sret_off]) |ir_ty| {
                    args[j] = self.e.defaultArg(args[j], ir_ty, param_types[j]);
                    continue;
                };
                args[j] = self.e.coerceArg(args[j], param_types[j]);
            }
        }
        // A `void`/`noreturn` call has no value, so it must stay
        // unnamed (LLVM rejects a named void result).
        const call_is_void_like = instruction.ty == .void or instruction.ty == .noreturn;
        const call_label: [*:0]const u8 = if (call_is_void_like or callee_uses_sret) "" else "call";
        var result = c.LLVMBuildCall2(self.e.builder, fn_ty, callee, args.ptr, arg_count, call_label);
        if (callee_func.call_conv.isC()) c.LLVMSetInstructionCallConv(result, LLVMEmitter.llvmCallConv(callee_func.call_conv));
        if (callee_abi != null and callee_abi.?.usesLlvmByvalAttr()) {
            for (byval_types, 0..) |maybe_raw, j| {
                const raw_ty = maybe_raw orelse continue;
                self.e.markByvalCallArg(result, @intCast(j + 1), raw_ty);
            }
        }
        if (callee_uses_sret) {
            // Mirror the function-decl `sret(<T>)` attribute on the call site so the
            // LLVM backend lowers arg 0 via x8 (AAPCS64) / hidden ptr (SysV AMD64).
            self.e.markSretArg(result, callee_raw_ret);
            result = self.e.residentPart(sret_slot, callee_func.ret);
        } else if (!call_is_void_like and callee_needs_c_abi) {
            // Coerce ABI return value (e.g. i64 / [2 x i64]) back to IR struct type if needed
            const expected_ty = self.e.toLLVMType(instruction.ty);
            result = self.e.coerceArg(result, expected_ty);
        }
        self.e.mapRef(result);
    }

    pub fn emitCallIndirect(self: Ops, instruction: *const Inst, call_op: CallIndirect) void {
        const callee = self.e.resolveRef(call_op.callee);

        // Get callee's IR type to resolve parameter types accurately
        const callee_ir_ty = self.e.getRefIRType(call_op.callee);
        const fn_params: ?[]const TypeId = if (callee_ir_ty) |cty| blk: {
            if (!cty.isBuiltin()) {
                const ci = self.e.ir_mod.types.get(cty);
                switch (ci) {
                    .function => |f| break :blk f.params,
                    .closure => |cl| break :blk cl.params,
                    else => {},
                }
            }
            break :blk null;
        } else null;

        // Read the fn-pointer type's calling convention. A C-convention fn
        // pointer's call site must mirror declareFunction's C-ABI signature
        // for an sx-defined callee of that convention: coerced params, coerced
        // small-struct return, sret for an indirect return.
        const fp_cc: ir_types.TypeInfo.CallConv = if (callee_ir_ty) |cty| blk: {
            if (!cty.isBuiltin()) {
                const ci = self.e.ir_mod.types.get(cty);
                if (ci == .function) break :blk ci.function.call_conv;
            }
            break :blk .default;
        } else .default;
        const fp_is_c_abi = fp_cc.isC();
        const fp_abi = self.e.abiLoweringFor(fp_cc);

        // A C-variadic fn-pointer type's call site is built variadic over its
        // FIXED prefix, so the tail arguments land in the ABI's variadic slots
        // rather than in named ones.
        const fp_is_c_variadic: bool = if (callee_ir_ty) |cty| blk: {
            if (!cty.isBuiltin()) {
                const ci = self.e.ir_mod.types.get(cty);
                if (ci == .function and ci.function.is_c_variadic) break :blk true;
            }
            break :blk false;
        } else false;

        // Default-conv fn-pointers under implicit-ctx carry a hidden
        // `*void` (the implicit __sx_ctx) at LLVM slot 0. The IR fn
        // type does not include it, so shift fn_params lookups by 1.
        const fp_ctx_slots: usize = if (callee_ir_ty) |cty| blk: {
            if (!self.e.ir_mod.has_implicit_ctx) break :blk 0;
            if (cty.isBuiltin()) break :blk 0;
            const ci = self.e.ir_mod.types.get(cty);
            switch (ci) {
                .function => |f| break :blk if (f.call_conv.isC()) @as(usize, 0) else 1,
                else => break :blk 0,
            }
        } else 0;

        const ir_ret: ?TypeId = if (callee_ir_ty) |cty| blk: {
            if (!cty.isBuiltin()) {
                const ci = self.e.ir_mod.types.get(cty);
                switch (ci) {
                    .function => |f| break :blk f.ret,
                    .closure => |cl| break :blk cl.ret,
                    else => {},
                }
            }
            break :blk null;
        } else null;
        const raw_ret_ty = self.e.toLLVMType(ir_ret orelse instruction.ty);

        // Mirror the callee declaration's hidden out-pointer at arg 0.
        const ret_ir = ir_ret orelse instruction.ty;
        const uses_sret = (fp_is_c_abi and ir_ret != null and fp_abi.needsByval(ir_ret.?, raw_ret_ty, false)) or
            (!fp_is_c_abi and self.e.returnsThroughSret(ret_ir, null, false));
        const sret_off: usize = if (uses_sret) 1 else 0;

        // An argument of a `void` param passes nothing. `passed_at[j]` is the
        // index in `call_op.args` of passed argument j.
        const passed_at = self.e.alloc.alloc(usize, call_op.args.len) catch unreachable;
        defer self.e.alloc.free(passed_at);
        var passed: usize = 0;
        for (0..call_op.args.len) |i| {
            if (fn_params) |fp| {
                if (i >= fp_ctx_slots and i - fp_ctx_slots < fp.len and fp[i - fp_ctx_slots] == .void) continue;
            }
            passed_at[passed] = i;
            passed += 1;
        }

        const total_args = passed + sret_off;
        const arg_count: c_uint = @intCast(total_args);
        const args = self.e.alloc.alloc(c.LLVMValueRef, total_args) catch unreachable;
        defer self.e.alloc.free(args);
        var sret_slot: c.LLVMValueRef = null;
        if (uses_sret) {
            sret_slot = self.e.residentSlot(ret_ir);
            args[0] = sret_slot;
        }
        for (passed_at[0..passed], 0..) |i, j| {
            args[j + sret_off] = self.e.resolveRef(call_op.args[i]);
        }

        const ret_ty = if (uses_sret)
            self.e.cached_void
        else if (fp_is_c_abi and ir_ret != null)
            fp_abi.abiCoerceParamTypeEx(ir_ret.?, raw_ret_ty, false)
        else
            raw_ret_ty;

        const param_tys = self.e.alloc.alloc(c.LLVMTypeRef, total_args) catch unreachable;
        defer self.e.alloc.free(param_tys);
        const byval_types = self.e.alloc.alloc(?c.LLVMTypeRef, total_args) catch unreachable;
        defer self.e.alloc.free(byval_types);
        @memset(byval_types, null);
        if (uses_sret) param_tys[0] = self.e.cached_ptr;
        if (fn_params) |fp| {
            var reg_budget = self.e.abiLowering().initRegBudget(uses_sret);
            for (passed_at[0..passed], 0..) |i, passed_j| {
                const j = passed_j + sret_off;
                // Slots 0..fp_ctx_slots are the implicit __sx_ctx
                // (passed as opaque ptr; not in fp).
                if (i < fp_ctx_slots) {
                    param_tys[j] = self.e.cached_ptr;
                    args[j] = self.e.coerceArg(args[j], self.e.cached_ptr);
                    continue;
                }
                const fp_idx = i - fp_ctx_slots;
                if (fp_idx < fp.len) {
                    const raw_struct = self.e.toLLVMType(fp[fp_idx]);
                    if (fp_is_c_abi) {
                        const cross = fp_abi.classifyParam(fp[fp_idx], raw_struct, false, &reg_budget);
                        if (cross == .indirect) {
                            args[j] = self.e.materializeByvalArg(args[j], fp[fp_idx]);
                            param_tys[j] = self.e.cached_ptr;
                            byval_types[j] = raw_struct;
                            continue;
                        }
                        param_tys[j] = cross.direct;
                        args[j] = self.e.coerceArg(args[j], cross.direct);
                    } else {
                        // A default-conv callee is declared with the
                        // default-ABI packing (≤8-byte non-HFA structs →
                        // i64); the indirect call type must match it.
                        const llvm_pty = self.e.abiCoerceDefaultParamType(fp[fp_idx], raw_struct);
                        param_tys[j] = llvm_pty;
                        args[j] = self.e.defaultArg(args[j], fp[fp_idx], llvm_pty);
                    }
                } else {
                    param_tys[j] = c.LLVMTypeOf(args[j]);
                }
            }
        } else {
            for (0..passed) |j| {
                param_tys[j + sret_off] = c.LLVMTypeOf(args[j + sret_off]);
            }
        }
        // A variadic type names only its fixed prefix; the call still passes
        // every argument.
        const named_count: c_uint = if (fp_is_c_variadic)
            @intCast(passedParamCount(fn_params.?) + sret_off)
        else
            arg_count;
        const fn_ty = c.LLVMFunctionType(ret_ty, param_tys.ptr, named_count, if (fp_is_c_variadic) 1 else 0);
        const icall_void_like = instruction.ty == .void or instruction.ty == .noreturn;
        var result = c.LLVMBuildCall2(self.e.builder, fn_ty, callee, args.ptr, arg_count, if (icall_void_like or uses_sret) "" else "icall");
        if (fp_is_c_abi) c.LLVMSetInstructionCallConv(result, LLVMEmitter.llvmCallConv(fp_cc));
        if (fp_is_c_abi and fp_abi.usesLlvmByvalAttr()) {
            for (byval_types, 0..) |maybe_raw, j| {
                const raw_ty = maybe_raw orelse continue;
                self.e.markByvalCallArg(result, @intCast(j + 1), raw_ty);
            }
        }

        if (uses_sret) {
            // Mirror the decl-side `sret(<T>)` attribute on the call site so
            // the backend routes arg 0 via x8 (AAPCS64) / hidden ptr (SysV).
            self.e.markSretArg(result, raw_ret_ty);
            result = self.e.residentPart(sret_slot, ret_ir);
        }

        // Coerce call result to instruction's expected type
        const expected_ty = self.e.toLLVMType(instruction.ty);
        if (!icall_void_like and !self.e.isMemoryResident(instruction.ty) and c.LLVMTypeOf(result) != expected_ty) {
            result = self.e.coerceArg(result, expected_ty);
        }
        self.e.mapRef(result);
    }

    // ── Call extensions ───────────────────────────────────────
    /// Resolve the `TypeId` (as a runtime `i64`) that a dynamic
    /// `type_name` / `type_is_unsigned` must operate on. A reflection
    /// builtin reads an `Any`'s runtime TYPE-TAG, never its raw payload:
    ///   - `.bare`: a `Type` value (a `.type_value` arg) — a bare i64 `TypeId`
    ///     index (e.g. `@typeOf(x)` directly) → the value itself.
    ///   - `.boxed`: an `Any` aggregate `{ tag, value }`. When the tag is
    ///     `.type_value`, the box carries a *Type value* (a `Type` boxed into an
    ///     `Any`, `{ .type_value, tid }`) → the TypeId is the payload.
    ///     Otherwise the box carries a *runtime value* whose type IS the tag
    ///     → use the tag as the TypeId. This is what makes `type_name(av)`
    ///     for `av : Any = 6` report `i64` (the held value's type), while
    ///     `type_name(@typeOf(x))` still names the held type.
    /// `.unresolved` is a hard tripwire: a type-resolution failure reached
    /// emission without a diagnostic.
    fn reflectArgTypeId(self: Ops, arg_ref: Ref, comptime label: []const u8) c.LLVMValueRef {
        const arg_val = self.e.resolveRef(arg_ref);
        return switch (self.e.reflectArgRepr(arg_ref)) {
            .unresolved => @panic(label ++ ": reflection arg IR-type unresolved — a type-resolution failure reached LLVM emission without a diagnostic"),
            .bare => arg_val,
            .boxed => blk: {
                const tag = c.LLVMBuildExtractValue(self.e.builder, arg_val, 1, "refl.tag");
                const payload = c.LLVMBuildExtractValue(self.e.builder, arg_val, 0, "refl.val");
                const type_tag = c.LLVMConstInt(self.e.cached_i64, @intCast(TypeId.type_value.index()), 0);
                const holds_type = c.LLVMBuildICmp(self.e.builder, c.LLVMIntEQ, tag, type_tag, "refl.istype");
                // The data word is the view's ADDRESS. When the box holds a
                // Type value, the TypeId sits BEHIND it (an 8-byte load) —
                // branch rather than select: an unconditional load would
                // overread a view of a smaller-than-8-byte value.
                const cur_fn = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(self.e.builder));
                const from_bb = c.LLVMGetInsertBlock(self.e.builder);
                const load_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "refl.loadtid");
                const join_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "refl.join");
                _ = c.LLVMBuildCondBr(self.e.builder, holds_type, load_bb, join_bb);
                c.LLVMPositionBuilderAtEnd(self.e.builder, load_bb);
                const ptr = c.LLVMBuildIntToPtr(self.e.builder, payload, self.e.cached_ptr, "refl.ptr");
                const loaded = c.LLVMBuildLoad2(self.e.builder, self.e.cached_i64, ptr, "refl.loaded");
                _ = c.LLVMBuildBr(self.e.builder, join_bb);
                c.LLVMPositionBuilderAtEnd(self.e.builder, join_bb);
                const phi = c.LLVMBuildPhi(self.e.builder, self.e.cached_i64, "refl.tid");
                var vals = [2]c.LLVMValueRef{ tag, loaded };
                var bbs = [2]c.LLVMBasicBlockRef{ from_bb, load_bb };
                c.LLVMAddIncoming(phi, &vals, &bbs, 2);
                break :blk phi;
            },
        };
    }

    /// Load `kind`'s tag-indexed runtime scalar table at `tag`.
    pub fn scalarTableRead(self: Ops, kind: Reflection.ScalarTableKind, tag: c.LLVMValueRef) c.LLVMValueRef {
        const arr_global = self.e.reflection().getOrBuildScalarTable(kind);
        const arr_len = switch (kind) {
            .canonical_type => self.e.canonical_type_array_len,
            .size => self.e.type_size_array_len,
            .alignment => self.e.type_align_array_len,
            .flags => self.e.is_flags_array_len,
            .member_count => self.e.member_count_array_len,
            .tag_type => self.e.variant_tag_type_array_len,
            .slice_len_info => self.e.slice_len_info_array_len,
            .optional_probe => self.e.optional_probe_array_len,
            .member_stride => self.e.member_stride_array_len,
        };
        const elem_ty = if (kind == .flags) self.e.cached_i1 else self.e.cached_i64;
        const arr_ty = c.LLVMArrayType(elem_ty, arr_len);
        var indices = [2]c.LLVMValueRef{ c.LLVMConstInt(self.e.cached_i64, 0, 0), tag };
        const gep = c.LLVMBuildInBoundsGEP2(self.e.builder, arr_ty, arr_global, &indices, 2, "rts.gep");
        return c.LLVMBuildLoad2(self.e.builder, elem_ty, gep, "rts.load");
    }

    /// Print how the binary reaches the current function, root first. Without
    /// it the reader sees only the last hop — and the question a staging error
    /// actually raises is "why is this in the runtime graph at all?".
    fn reportRuntimePath(self: Ops, callee_name: []const u8) void {
        const reach = &(self.e.reach orelse return);
        const here = ir_inst.FuncId.fromIndex(self.e.current_func_idx);
        const path = reach.pathTo(self.e.alloc, here) catch return;
        defer self.e.alloc.free(path);
        if (path.len == 0) return; // not reachable from a root: nothing to show
        std.debug.print("  reached from the runtime graph:\n", .{});
        for (path, 0..) |fid, i| {
            const n = self.e.ir_mod.types.getString(self.e.ir_mod.functions.items[fid.index()].name);
            std.debug.print("    {s}{s}\n", .{ if (i == 0) "" else "-> ", n });
        }
        std.debug.print("    -> {s}   (compile-time only)\n", .{callee_name});
    }

    pub fn emitCallBuiltin(self: Ops, instruction: *const Inst, bi: BuiltinCall) void {
        // Builtins that map to libc functions or LLVM intrinsics
        switch (bi.builtin) {
            .math_sqrt,
            .math_floor,
            .math_ceil,
            .math_trunc,
            .math_round,
            .math_sin,
            .math_cos,
            .math_exp,
            .math_exp2,
            .math_log,
            .math_log2,
            .math_log10,
            => {
                const val = self.e.resolveRef(bi.args[0]);
                const val_ty = c.LLVMTypeOf(val);
                var overloads = [_]c.LLVMTypeRef{val_ty};
                const name: []const u8 = switch (bi.builtin) {
                    .math_sqrt => "llvm.sqrt",
                    .math_floor => "llvm.floor",
                    .math_ceil => "llvm.ceil",
                    .math_trunc => "llvm.trunc",
                    .math_round => "llvm.round",
                    .math_sin => "llvm.sin",
                    .math_cos => "llvm.cos",
                    .math_exp => "llvm.exp",
                    .math_exp2 => "llvm.exp2",
                    .math_log => "llvm.log",
                    .math_log2 => "llvm.log2",
                    .math_log10 => "llvm.log10",
                    else => unreachable,
                };
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                var args = [_]c.LLVMValueRef{val};
                self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 1, @tagName(bi.builtin)));
            },
            .math_abs => {
                const val = self.e.resolveRef(bi.args[0]);
                const val_ty = c.LLVMTypeOf(val);
                const elem_ty = if (c.LLVMGetTypeKind(val_ty) == c.LLVMVectorTypeKind) c.LLVMGetElementType(val_ty) else val_ty;
                const elem_kind = c.LLVMGetTypeKind(elem_ty);
                var overloads = [_]c.LLVMTypeRef{val_ty};
                if (elem_kind == c.LLVMFloatTypeKind or elem_kind == c.LLVMDoubleTypeKind) {
                    const name = "llvm.fabs";
                    const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                    const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                    const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                    var args = [_]c.LLVMValueRef{val};
                    self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 1, "fabs"));
                } else {
                    const name = "llvm.abs";
                    const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                    const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                    const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                    var args = [_]c.LLVMValueRef{ val, c.LLVMConstInt(self.e.cached_i1, 0, 0) };
                    self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 2, "iabs"));
                }
            },
            .math_copysign, .math_pow => {
                const a = self.e.resolveRef(bi.args[0]);
                const b = self.e.resolveRef(bi.args[1]);
                const val_ty = c.LLVMTypeOf(a);
                var overloads = [_]c.LLVMTypeRef{val_ty};
                const name: []const u8 = if (bi.builtin == .math_copysign) "llvm.copysign" else "llvm.pow";
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                var args = [_]c.LLVMValueRef{ a, b };
                self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 2, @tagName(bi.builtin)));
            },
            .math_fma => {
                const a = self.e.resolveRef(bi.args[0]);
                const b = self.e.resolveRef(bi.args[1]);
                const d = self.e.resolveRef(bi.args[2]);
                const val_ty = c.LLVMTypeOf(a);
                var overloads = [_]c.LLVMTypeRef{val_ty};
                const name = "llvm.fma";
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                var args = [_]c.LLVMValueRef{ a, b, d };
                self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 3, "fma"));
            },
            .math_tan, .math_asin, .math_acos, .math_atan => {
                const val = self.e.resolveRef(bi.args[0]);
                const is_f32 = c.LLVMGetTypeKind(c.LLVMTypeOf(val)) == c.LLVMFloatTypeKind;
                const f = self.e.getOrDeclareLibmUnary(bi.builtin, is_f32);
                var args = [_]c.LLVMValueRef{val};
                self.e.mapRef(c.LLVMBuildCall2(self.e.builder, self.e.getLibmUnaryType(is_f32), f, &args, 1, @tagName(bi.builtin)));
            },
            .math_atan2 => {
                const y = self.e.resolveRef(bi.args[0]);
                const x = self.e.resolveRef(bi.args[1]);
                const is_f32 = c.LLVMGetTypeKind(c.LLVMTypeOf(y)) == c.LLVMFloatTypeKind;
                const f = self.e.getOrDeclareLibmBinary(bi.builtin, is_f32);
                var args = [_]c.LLVMValueRef{ y, x };
                self.e.mapRef(c.LLVMBuildCall2(self.e.builder, self.e.getLibmBinaryType(is_f32), f, &args, 2, "atan2"));
            },
            .math_add_overflow, .math_sub_overflow, .math_mul_overflow => {
                const a = self.e.resolveRef(bi.args[0]);
                const b = self.e.resolveRef(bi.args[1]);
                const val_ty = c.LLVMTypeOf(a);
                const arg_ir_ty = self.e.ir_mod.types.get(instruction.ty).@"struct".fields[0].ty;
                const signed = self.e.ir_mod.types.integerLayout(arg_ir_ty).?.signed;
                const name: []const u8 = switch (bi.builtin) {
                    .math_add_overflow => if (signed) "llvm.sadd.with.overflow" else "llvm.uadd.with.overflow",
                    .math_sub_overflow => if (signed) "llvm.ssub.with.overflow" else "llvm.usub.with.overflow",
                    .math_mul_overflow => if (signed) "llvm.smul.with.overflow" else "llvm.umul.with.overflow",
                    else => unreachable,
                };
                var overloads = [_]c.LLVMTypeRef{val_ty};
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                var args = [_]c.LLVMValueRef{ a, b };
                const pair = c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 2, "ov.pair");
                const val = c.LLVMBuildExtractValue(self.e.builder, pair, 0, "ov.val");
                const flag = c.LLVMBuildExtractValue(self.e.builder, pair, 1, "ov.flag");
                var result = c.LLVMGetUndef(self.e.toLLVMType(instruction.ty));
                result = c.LLVMBuildInsertValue(self.e.builder, result, val, 0, "ov.r0");
                result = c.LLVMBuildInsertValue(self.e.builder, result, flag, 1, "ov.r1");
                self.e.mapRef(result);
            },
            .math_saturating_add, .math_saturating_sub => {
                const a = self.e.resolveRef(bi.args[0]);
                const b = self.e.resolveRef(bi.args[1]);
                const val_ty = c.LLVMTypeOf(a);
                const elem_ir_ty = if (!instruction.ty.isBuiltin() and self.e.ir_mod.types.get(instruction.ty) == .vector)
                    self.e.ir_mod.types.get(instruction.ty).vector.element
                else
                    instruction.ty;
                const signed = self.e.ir_mod.types.integerLayout(elem_ir_ty).?.signed;
                const name: []const u8 = switch (bi.builtin) {
                    .math_saturating_add => if (signed) "llvm.sadd.sat" else "llvm.uadd.sat",
                    .math_saturating_sub => if (signed) "llvm.ssub.sat" else "llvm.usub.sat",
                    else => unreachable,
                };
                var overloads = [_]c.LLVMTypeRef{val_ty};
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                var args = [_]c.LLVMValueRef{ a, b };
                self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 2, @tagName(bi.builtin)));
            },
            .bit_leading_zeros, .bit_trailing_zeros, .bit_count_ones => {
                const val = self.e.resolveRef(bi.args[0]);
                var overloads = [_]c.LLVMTypeRef{c.LLVMTypeOf(val)};
                const name: []const u8 = switch (bi.builtin) {
                    .bit_leading_zeros => "llvm.ctlz",
                    .bit_trailing_zeros => "llvm.cttz",
                    else => "llvm.ctpop",
                };
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                // A zero input is defined: its count is the width.
                var args = [_]c.LLVMValueRef{ val, c.LLVMConstInt(self.e.cached_i1, 0, 0) };
                const arity: c_uint = if (bi.builtin == .bit_count_ones) 1 else 2;
                const count = c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, arity, @tagName(bi.builtin));
                self.e.mapRef(c.LLVMBuildZExtOrBitCast(self.e.builder, count, self.e.cached_i64, "count"));
            },
            .bit_byte_swap => {
                const val = self.e.resolveRef(bi.args[0]);
                const val_ty = c.LLVMTypeOf(val);
                if (c.LLVMGetIntTypeWidth(val_ty) == 8) {
                    self.e.mapRef(val);
                } else {
                    var overloads = [_]c.LLVMTypeRef{val_ty};
                    const name = "llvm.bswap";
                    const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                    const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                    const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                    var args = [_]c.LLVMValueRef{val};
                    self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 1, "bswap"));
                }
            },
            .bit_reverse => {
                const val = self.e.resolveRef(bi.args[0]);
                var overloads = [_]c.LLVMTypeRef{c.LLVMTypeOf(val)};
                const name = "llvm.bitreverse";
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                var args = [_]c.LLVMValueRef{val};
                self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 1, "bitrev"));
            },
            .bit_rotate_left, .bit_rotate_right => {
                const val = self.e.resolveRef(bi.args[0]);
                const amt = self.e.resolveRef(bi.args[1]);
                var overloads = [_]c.LLVMTypeRef{c.LLVMTypeOf(val)};
                const name: []const u8 = if (bi.builtin == .bit_rotate_left) "llvm.fshl" else "llvm.fshr";
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                var args = [_]c.LLVMValueRef{ val, val, amt };
                self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 3, @tagName(bi.builtin)));
            },
            .simd_mask => {
                const lanes = self.e.resolveRef(bi.args[0]);
                const set = c.LLVMBuildICmp(self.e.builder, c.LLVMIntNE, lanes, c.LLVMConstNull(c.LLVMTypeOf(lanes)), "lanes");
                const width = c.LLVMGetVectorSize(c.LLVMTypeOf(lanes));
                const bits = c.LLVMBuildBitCast(self.e.builder, set, c.LLVMIntTypeInContext(self.e.context, width), "mask");
                self.e.mapRef(c.LLVMBuildZExtOrBitCast(self.e.builder, bits, self.e.toLLVMType(instruction.ty), "mask"));
            },
            .simd_select => {
                const cond = self.e.resolveRef(bi.args[0]);
                const a = self.e.resolveRef(bi.args[1]);
                const b = self.e.resolveRef(bi.args[2]);
                const mask = c.LLVMBuildICmp(self.e.builder, c.LLVMIntNE, cond, c.LLVMConstNull(c.LLVMTypeOf(cond)), "sel.m");
                self.e.mapRef(c.LLVMBuildSelect(self.e.builder, mask, a, b, "vsel"));
            },
            .simd_min, .simd_max => {
                const a = self.e.resolveRef(bi.args[0]);
                const b = self.e.resolveRef(bi.args[1]);
                const vec_ty = c.LLVMTypeOf(a);
                const elem = self.e.ir_mod.types.get(instruction.ty).vector.element;
                const is_min = bi.builtin == .simd_min;
                const name: []const u8 = if (elem == .f32 or elem == .f64)
                    (if (is_min) "llvm.minnum" else "llvm.maxnum")
                else if (self.e.ir_mod.types.integerLayout(elem).?.signed)
                    (if (is_min) "llvm.smin" else "llvm.smax")
                else
                    (if (is_min) "llvm.umin" else "llvm.umax");
                var overloads = [_]c.LLVMTypeRef{vec_ty};
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                var args = [_]c.LLVMValueRef{ a, b };
                self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 2, @tagName(bi.builtin)));
            },
            .simd_reduce_add => {
                const vec = self.e.resolveRef(bi.args[0]);
                const vec_ty = c.LLVMTypeOf(vec);
                const elem = instruction.ty;
                var overloads = [_]c.LLVMTypeRef{vec_ty};
                if (elem == .f32 or elem == .f64) {
                    const name = "llvm.vector.reduce.fadd";
                    const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                    const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                    const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                    const neg_zero = c.LLVMConstReal(self.e.toLLVMType(elem), -0.0);
                    var args = [_]c.LLVMValueRef{ neg_zero, vec };
                    self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 2, "vred.fadd"));
                } else {
                    const name = "llvm.vector.reduce.add";
                    const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                    const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                    const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                    var args = [_]c.LLVMValueRef{vec};
                    self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 1, "vred.add"));
                }
            },
            .simd_reduce_min, .simd_reduce_max => {
                const vec = self.e.resolveRef(bi.args[0]);
                const vec_ty = c.LLVMTypeOf(vec);
                const elem = instruction.ty;
                const is_min = bi.builtin == .simd_reduce_min;
                const name: []const u8 = if (elem == .f32 or elem == .f64)
                    (if (is_min) "llvm.vector.reduce.fmin" else "llvm.vector.reduce.fmax")
                else if (self.e.ir_mod.types.integerLayout(elem).?.signed)
                    (if (is_min) "llvm.vector.reduce.smin" else "llvm.vector.reduce.smax")
                else
                    (if (is_min) "llvm.vector.reduce.umin" else "llvm.vector.reduce.umax");
                var overloads = [_]c.LLVMTypeRef{vec_ty};
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, &overloads, overloads.len);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, &overloads, overloads.len);
                var args = [_]c.LLVMValueRef{vec};
                self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, decl, &args, 1, @tagName(bi.builtin)));
            },
            .type_name => {
                // Dynamic `type_name(t)` at runtime: resolve the TypeId
                // the arg denotes (reading an `Any`'s runtime type-tag,
                // not its payload — see `reflectArgTypeId`), GEP into the
                // compiler-emitted `__sx_type_names` global, load the
                // string.
                const tid_idx = self.reflectArgTypeId(bi.args[0], "type_name");
                const arr_global = self.e.reflection().getOrBuildTypeNameArray();
                const arr_len = self.e.type_name_array_len;
                const string_ty = self.e.getStringStructType();
                const arr_ty = c.LLVMArrayType(string_ty, arr_len);
                const zero = c.LLVMConstInt(self.e.cached_i64, 0, 0);
                var indices = [2]c.LLVMValueRef{ zero, tid_idx };
                const gep = c.LLVMBuildInBoundsGEP2(self.e.builder, arr_ty, arr_global, &indices, 2, "tn.gep");
                const result = c.LLVMBuildLoad2(self.e.builder, string_ty, gep, "tn.load");
                self.e.mapRef(result);
            },
            .read_integer => {
                const av = self.e.resolveRef(bi.args[0]);
                const raw = c.LLVMBuildExtractValue(self.e.builder, av, 0, "ri.data");
                const tag = c.LLVMBuildExtractValue(self.e.builder, av, 1, "ri.tag");
                const ptr = c.LLVMBuildIntToPtr(self.e.builder, raw, self.e.cached_ptr, "ri.ptr");
                const function = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(self.e.builder));
                const invalid = c.LLVMAppendBasicBlockInContext(self.e.context, function, "ri.invalid");
                const merge = c.LLVMAppendBasicBlockInContext(self.e.context, function, "ri.merge");
                const dispatch = c.LLVMBuildSwitch(self.e.builder, tag, invalid, 0);
                c.LLVMPositionBuilderAtEnd(self.e.builder, invalid);
                _ = c.LLVMBuildUnreachable(self.e.builder);
                c.LLVMPositionBuilderAtEnd(self.e.builder, merge);
                const result = c.LLVMBuildPhi(self.e.builder, self.e.cached_i64, "ri.value");
                for (0..self.e.ir_mod.types.infos.items.len) |idx| {
                    const tid = TypeId.fromIndex(@intCast(idx));
                    const layout = self.e.ir_mod.types.integerLayout(tid) orelse continue;
                    const bb = c.LLVMAppendBasicBlockInContext(self.e.context, function, "ri.load");
                    c.LLVMAddCase(dispatch, c.LLVMConstInt(self.e.cached_i64, idx, 0), bb);
                    c.LLVMPositionBuilderAtEnd(self.e.builder, bb);
                    const loaded = self.buildLoad(tid, ptr, "ri.exact", false);
                    const value = if (layout.width == 64) loaded else if (layout.signed)
                        c.LLVMBuildSExt(self.e.builder, loaded, self.e.cached_i64, "ri.signed")
                    else
                        c.LLVMBuildZExt(self.e.builder, loaded, self.e.cached_i64, "ri.unsigned");
                    _ = c.LLVMBuildBr(self.e.builder, merge);
                    var values = [_]c.LLVMValueRef{value};
                    var blocks = [_]c.LLVMBasicBlockRef{bb};
                    c.LLVMAddIncoming(result, &values, &blocks, 1);
                }
                c.LLVMPositionBuilderAtEnd(self.e.builder, merge);
                self.e.mapRef(result);
            },
            .is_unsigned => {
                // Dynamic `type_is_unsigned(t)`: resolve the TypeId the arg
                // denotes (reading an `Any`'s runtime type-tag, not its
                // payload — see `reflectArgTypeId`), GEP into the
                // `__sx_type_is_unsigned` table, load the i1. Mirrors the
                // `type_name` runtime lookup.
                const tid_idx = self.reflectArgTypeId(bi.args[0], "is_unsigned");
                const arr_global = self.e.reflection().getOrBuildTypeIsUnsignedArray();
                const arr_len = self.e.type_is_unsigned_array_len;
                const arr_ty = c.LLVMArrayType(self.e.cached_i1, arr_len);
                const zero = c.LLVMConstInt(self.e.cached_i64, 0, 0);
                var indices = [2]c.LLVMValueRef{ zero, tid_idx };
                const gep = c.LLVMBuildInBoundsGEP2(self.e.builder, arr_ty, arr_global, &indices, 2, "tiu.gep");
                const result = c.LLVMBuildLoad2(self.e.builder, self.e.cached_i1, gep, "tiu.load");
                self.e.mapRef(result);
            },
            .@"rt_@sizeOf", .@"rt_@alignOf", .rt_is_flags, .rt_member_count, .rt_variant_tag_type, .rt_slice_len_info, .rt_optional_probe => {
                // Runtime-Type scalar reflection: resolve the tag the
                // arg denotes (any → its type-tag), GEP the builtin's lazy
                // table, load. Same shape as the type_name/is_unsigned arms.
                const kind: Reflection.ScalarTableKind = switch (bi.builtin) {
                    .@"rt_@sizeOf" => .size,
                    .@"rt_@alignOf" => .alignment,
                    .rt_is_flags => .flags,
                    .rt_member_count => .member_count,
                    .rt_variant_tag_type => .tag_type,
                    .rt_slice_len_info => .slice_len_info,
                    .rt_optional_probe => .optional_probe,
                    else => unreachable,
                };
                const tid_idx = self.reflectArgTypeId(bi.args[0], "runtime reflection");
                self.e.mapRef(self.scalarTableRead(kind, tid_idx));
            },
            .rt_member_type, .rt_field_offset => {
                // Member-view runtime reads: master [N x ptr] by tag →
                // per-type array → [idx]. A strided kind holds ONE row: its
                // member type answers at every index and its offset is the
                // index scaled by the stride. OOB idx is documented UB
                // (inbounds GEP).
                const kind: Reflection.MemberTableKind = switch (bi.builtin) {
                    .rt_member_type => .types,
                    .rt_field_offset => .offsets,
                    else => unreachable,
                };
                const tag = self.reflectArgTypeId(bi.args[0], "runtime reflection");
                var idx = self.e.resolveRef(bi.args[1]);
                if (c.LLVMTypeOf(idx) != self.e.cached_i64)
                    idx = c.LLVMBuildZExt(self.e.builder, idx, self.e.cached_i64, "mi.z");
                const zero = c.LLVMConstInt(self.e.cached_i64, 0, 0);
                const stride = self.scalarTableRead(.member_stride, tag);
                const strided = c.LLVMBuildICmp(self.e.builder, c.LLVMIntSGE, stride, zero, "mi.strided");

                const master = self.e.reflection().getOrBuildMemberPtrs(kind);
                const master_len = switch (kind) {
                    .types => self.e.member_type_ptrs_len,
                    .offsets => self.e.field_offset_ptrs_len,
                };
                const master_ty = c.LLVMArrayType(self.e.cached_ptr, master_len);
                var mindices = [2]c.LLVMValueRef{ zero, tag };
                const slot_gep = c.LLVMBuildInBoundsGEP2(self.e.builder, master_ty, master, &mindices, 2, "mi.slot");
                const per_type = c.LLVMBuildLoad2(self.e.builder, self.e.cached_ptr, slot_gep, "mi.arr");
                const elem_ty = self.e.cached_i64;
                var eindices = [1]c.LLVMValueRef{c.LLVMBuildSelect(self.e.builder, strided, zero, idx, "mi.row")};
                const egep = c.LLVMBuildInBoundsGEP2(self.e.builder, elem_ty, per_type, &eindices, 1, "mi.gep");
                const row = c.LLVMBuildLoad2(self.e.builder, elem_ty, egep, "mi.load");
                self.e.mapRef(switch (kind) {
                    .types => row,
                    .offsets => c.LLVMBuildSelect(
                        self.e.builder,
                        strided,
                        c.LLVMBuildMul(self.e.builder, idx, stride, "mi.stride"),
                        row,
                        "mi.off",
                    ),
                });
            },
            .@"@typeInfo" => {
                // Runtime `@typeInfo(tp)`: master [N x ptr] by tag → record ptr
                // → load the whole record AS the sx TypeInfo LLVM type (bytes
                // match by construction).
                const tag = self.reflectArgTypeId(bi.args[0], "@typeInfo");
                const master = self.e.reflection().getOrBuildTypeInfoRecords(instruction.ty);
                const master_len = self.e.type_info_records_len;
                const master_ty = c.LLVMArrayType(self.e.cached_ptr, master_len);
                const zero = c.LLVMConstInt(self.e.cached_i64, 0, 0);
                var indices = [2]c.LLVMValueRef{ zero, tag };
                const slot = c.LLVMBuildInBoundsGEP2(self.e.builder, master_ty, master, &indices, 2, "ti.slot");
                const rec_ptr = c.LLVMBuildLoad2(self.e.builder, self.e.cached_ptr, slot, "ti.rec");
                self.e.mapRef(self.buildLoad(instruction.ty, rec_ptr, "ti.val", false));
            },
            .rt_type_eq => {
                const ta = self.reflectArgTypeId(bi.args[0], "@typeEq");
                const tb = self.reflectArgTypeId(bi.args[1], "@typeEq");
                self.e.mapRef(c.LLVMBuildICmp(self.e.builder, c.LLVMIntEQ, self.scalarTableRead(.canonical_type, ta), self.scalarTableRead(.canonical_type, tb), "rteq"));
            },
            .trap => {
                const name = "llvm.trap";
                const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
                const decl = c.LLVMGetIntrinsicDeclaration(self.e.llvm_module, id, null, 0);
                const fn_ty = c.LLVMIntrinsicGetType(self.e.context, id, null, 0);
                _ = c.LLVMBuildCall2(self.e.builder, fn_ty, decl, null, 0, "");
                self.e.advanceRefCounter();
            },
            .mem_copy, .mem_move, .mem_set => {
                const dst = self.e.resolveRef(bi.args[0]);
                const len = self.memLength(bi.args[2]);
                _ = switch (bi.builtin) {
                    .mem_copy => c.LLVMBuildMemCpy(self.e.builder, dst, 1, self.e.resolveRef(bi.args[1]), 1, len),
                    .mem_move => c.LLVMBuildMemMove(self.e.builder, dst, 1, self.e.resolveRef(bi.args[1]), 1, len),
                    .mem_set => c.LLVMBuildMemSet(self.e.builder, dst, self.e.coerceArg(self.e.resolveRef(bi.args[1]), self.e.cached_i8), len, 1),
                    else => unreachable,
                };
                self.e.advanceRefCounter();
            },
            .mem_cmp => {
                const len = self.memLength(bi.args[2]);
                if (c.LLVMIsAConstantInt(len) != null and c.LLVMConstIntGetZExtValue(len) == 0) {
                    self.e.mapRef(c.LLVMConstInt(self.e.cached_i32, 0, 0));
                    return;
                }
                const a = self.e.resolveRef(bi.args[0]);
                const b = self.e.resolveRef(bi.args[1]);
                const memcmp_fn = self.e.getOrDeclareMemcmp();
                const fn_ty = c.LLVMGlobalGetValueType(memcmp_fn);
                var args = [_]c.LLVMValueRef{ a, b, len };
                const positive = c.LLVMIsAConstantInt(len) != null and c.LLVMConstIntGetSExtValue(len) > 0;
                if (positive) {
                    self.e.mapRef(c.LLVMBuildCall2(self.e.builder, fn_ty, memcmp_fn, &args, 3, "memcmp"));
                    return;
                }
                // A length of 0 compares no byte, and its pointers can be null,
                // which memcmp must not receive.
                const builder = self.e.builder;
                const cur_fn = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(builder));
                const call_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "memcmp.call");
                const merge_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "memcmp.merge");
                const cur_bb = c.LLVMGetInsertBlock(builder);
                const empty = c.LLVMBuildICmp(builder, c.LLVMIntEQ, len, c.LLVMConstInt(c.LLVMTypeOf(len), 0, 0), "memcmp.empty");
                _ = c.LLVMBuildCondBr(builder, empty, merge_bb, call_bb);
                c.LLVMPositionBuilderAtEnd(builder, call_bb);
                const result = c.LLVMBuildCall2(builder, fn_ty, memcmp_fn, &args, 3, "memcmp");
                _ = c.LLVMBuildBr(builder, merge_bb);
                c.LLVMPositionBuilderAtEnd(builder, merge_bb);
                const phi = c.LLVMBuildPhi(builder, self.e.cached_i32, "memcmp.result");
                var phi_vals = [_]c.LLVMValueRef{ c.LLVMConstInt(self.e.cached_i32, 0, 0), result };
                var phi_bbs = [_]c.LLVMBasicBlockRef{ cur_bb, call_bb };
                c.LLVMAddIncoming(phi, &phi_vals, &phi_bbs, 2);
                self.e.mapRef(phi);
            },
            else => {
                // @sizeOf, cast — handled by lowering or codegen glue
                self.e.mapRef(self.e.undefOf(instruction.ty));
            },
        }
    }

    /// A byte-memory length at the target size type: a signed integer
    /// sign-extends, an unsigned one zero-extends, a wider one truncates.
    fn memLength(self: Ops, ref: Ref) c.LLVMValueRef {
        const val = self.e.resolveRef(ref);
        const size_ty = self.e.sizeType();
        const from = c.LLVMGetIntTypeWidth(c.LLVMTypeOf(val));
        const to = c.LLVMGetIntTypeWidth(size_ty);
        if (from == to) return val;
        if (from > to) return c.LLVMBuildTrunc(self.e.builder, val, size_ty, "len.trunc");
        const signed = if (self.e.getRefIRType(ref)) |ty|
            if (self.e.ir_mod.types.integerLayout(ty)) |layout| layout.signed else false
        else
            false;
        return if (signed)
            c.LLVMBuildSExt(self.e.builder, val, size_ty, "len.sext")
        else
            c.LLVMBuildZExt(self.e.builder, val, size_ty, "len.zext");
    }

    pub fn emitCallClosure(self: Ops, instruction: *const Inst, call_op: CallIndirect) void {
        // Closure: { fnPtr, env }.
        //
        // ABI (when module.has_implicit_ctx):
        //   trampoline signature: (__sx_ctx, env, args...)
        //   call_op.args[0]      = __sx_ctx (prepended by lowering)
        //   call_op.args[1..]    = user args
        //   extracted env_ptr     = inserted at LLVM slot 1
        //
        // ABI (without implicit_ctx):
        //   trampoline signature: (env, args...)
        //   call_op.args         = user args (no ctx prepend)
        //   extracted env_ptr     = inserted at LLVM slot 0
        const closure = self.e.resolveRef(call_op.callee);
        const cl_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(closure));
        if (cl_kind != c.LLVMStructTypeKind) {
            self.e.mapRef(self.e.undefOf(instruction.ty));
            return;
        }
        const fn_ptr = c.LLVMBuildExtractValue(self.e.builder, closure, 0, "cl.fn");
        const env_ptr = c.LLVMBuildExtractValue(self.e.builder, closure, 1, "cl.env");

        // Get the closure's declared parameter types from the IR type system
        const callee_ir_ty = self.e.getRefIRType(call_op.callee);
        const closure_params: ?[]const TypeId = if (callee_ir_ty) |cty| blk: {
            if (!cty.isBuiltin()) {
                const ci = self.e.ir_mod.types.get(cty);
                if (ci == .closure) break :blk ci.closure.params;
            }
            break :blk null;
        } else null;

        const has_ctx = self.e.ir_mod.has_implicit_ctx;
        const user_args_offset_in_op: usize = if (has_ctx) 1 else 0;
        const user_args = call_op.args[@min(user_args_offset_in_op, call_op.args.len)..];
        // An argument of a `void` param passes nothing. `passed_at[j]` is the
        // index in `user_args` of passed user argument j.
        const passed_at = self.e.alloc.alloc(usize, user_args.len) catch unreachable;
        defer self.e.alloc.free(passed_at);
        var user_args_count: usize = 0;
        for (0..user_args.len) |i| {
            if (closure_params) |cp| {
                if (i < cp.len and cp[i] == .void) continue;
            }
            passed_at[user_args_count] = i;
            user_args_count += 1;
        }
        const uses_sret = self.e.returnsThroughSret(instruction.ty, null, false);
        const ctx_slots: usize = (if (has_ctx) @as(usize, 1) else 0) + (if (uses_sret) @as(usize, 1) else 0);
        const total_args = ctx_slots + 1 + user_args_count; // [sret?] + [ctx?] + env + user_args

        const args = self.e.alloc.alloc(c.LLVMValueRef, total_args) catch unreachable;
        defer self.e.alloc.free(args);
        const sret_slot: c.LLVMValueRef = if (uses_sret) self.e.residentSlot(instruction.ty) else null;
        if (uses_sret) args[0] = sret_slot;
        if (has_ctx) {
            args[ctx_slots - 1] = self.e.resolveRef(call_op.args[0]); // ctx
        }
        args[ctx_slots] = env_ptr;
        for (passed_at[0..user_args_count], 0..) |i, j| {
            args[ctx_slots + 1 + j] = self.e.resolveRef(user_args[i]);
        }

        // Build function type using declared param types (not arg types).
        // closure_params is user-visible (no ctx, no env), so they line
        // up with args[ctx_slots+1..].
        const ret_ty = if (uses_sret) self.e.cached_void else self.e.toLLVMType(instruction.ty);
        const param_tys = self.e.alloc.alloc(c.LLVMTypeRef, total_args) catch unreachable;
        defer self.e.alloc.free(param_tys);
        for (param_tys[0..ctx_slots]) |*ty| ty.* = self.e.cached_ptr; // sret, __sx_ctx
        param_tys[ctx_slots] = self.e.cached_ptr; // env
        if (closure_params) |cp| {
            for (passed_at[0..user_args_count], 0..) |i, j| {
                const param_ir_ty = if (i < cp.len) cp[i] else null;
                if (param_ir_ty) |pty| {
                    // The trampoline's declared signature carries the
                    // default-ABI packing (≤8-byte non-HFA structs → i64);
                    // the indirect call type must match it.
                    const llvm_pty = self.e.abiCoerceDefaultParamType(pty, self.e.toLLVMType(pty));
                    param_tys[ctx_slots + 1 + j] = llvm_pty;
                    args[ctx_slots + 1 + j] = self.e.defaultArg(args[ctx_slots + 1 + j], pty, llvm_pty);
                } else {
                    param_tys[ctx_slots + 1 + j] = c.LLVMTypeOf(args[ctx_slots + 1 + j]);
                }
            }
        } else {
            for (0..user_args_count) |j| {
                param_tys[ctx_slots + 1 + j] = c.LLVMTypeOf(args[ctx_slots + 1 + j]);
            }
        }
        const fn_ty = c.LLVMFunctionType(ret_ty, param_tys.ptr, @intCast(total_args), 0);

        const is_void = instruction.ty == .void or instruction.ty == .noreturn;
        const result = c.LLVMBuildCall2(self.e.builder, fn_ty, fn_ptr, args.ptr, @intCast(total_args), if (is_void or uses_sret) "" else "ccall");
        if (uses_sret) {
            self.e.markSretArg(result, self.e.toLLVMType(instruction.ty));
            self.e.mapRef(self.e.residentPart(sret_slot, instruction.ty));
        } else if (!is_void) {
            self.e.mapRef(result);
        } else {
            self.e.advanceRefCounter();
        }
    }

    // ── Struct ops ────────────────────────────────────────────
    pub fn emitStructInit(self: Ops, instruction: *const Inst, agg: Aggregate) void {
        const struct_ty = self.e.toLLVMType(instruction.ty);
        if (self.e.isMemoryResident(instruction.ty)) return self.emitResidentInit(instruction.ty, struct_ty, agg);
        const type_kind = c.LLVMGetTypeKind(struct_ty);
        // For vector types, use InsertElement instead of InsertValue
        const is_vector = type_kind == c.LLVMVectorTypeKind or type_kind == c.LLVMScalableVectorTypeKind;
        // For array types, get expected element type for coercion
        const is_array = type_kind == c.LLVMArrayTypeKind;
        const elem_llvm_ty = if (is_array) c.LLVMGetElementType(struct_ty) else null;
        var result = c.LLVMGetUndef(struct_ty);
        for (agg.fields, 0..) |field_ref, i| {
            // A `void` (zero-sized) struct/tuple field lowers to a zero-width
            // `[0 x i8]` slot (see `TypeLowering.fieldLLVMType`); it carries no
            // data. Skip inserting a value — the field's lowered ref is an i64
            // placeholder (`emitConstInt`'s void path) whose type mismatches the
            // slot and would corrupt the aggregate. The undef `[0 x i8]` element
            // is already the correct zero-width value.
            const field_is_void = switch (self.e.ir_mod.types.get(instruction.ty)) {
                .@"struct" => |s| i < s.fields.len and s.fields[i].ty == .void,
                .failable => |f| blk: {
                    const n = self.e.ir_mod.types.failableValueSlotCount(f);
                    break :blk i < n and self.e.ir_mod.types.failableValueSlotType(f, i) == .void;
                },
                else => false,
            };
            if (field_is_void) continue;
            var field_val = self.e.resolveRef(field_ref);
            if (is_vector) {
                // Coerce element to match vector element type
                const vec_elem_ty = c.LLVMGetElementType(struct_ty);
                const val_ty = c.LLVMTypeOf(field_val);
                if (val_ty != vec_elem_ty) {
                    field_val = self.e.coerceArg(field_val, vec_elem_ty);
                }
                const idx = c.LLVMConstInt(self.e.cached_i32, @intCast(i), 0);
                result = c.LLVMBuildInsertElement(self.e.builder, result, field_val, idx, "vi");
            } else {
                // Coerce element to match array element type if needed
                if (elem_llvm_ty) |elt| {
                    const val_ty = c.LLVMTypeOf(field_val);
                    if (val_ty != elt) {
                        const val_kind = c.LLVMGetTypeKind(val_ty);
                        const elt_kind = c.LLVMGetTypeKind(elt);
                        if (val_kind == c.LLVMIntegerTypeKind and elt_kind == c.LLVMIntegerTypeKind) {
                            const val_w = c.LLVMGetIntTypeWidth(val_ty);
                            const elt_w = c.LLVMGetIntTypeWidth(elt);
                            if (val_w > elt_w) {
                                field_val = c.LLVMBuildTrunc(self.e.builder, field_val, elt, "atrunc");
                            } else if (val_w < elt_w) {
                                field_val = c.LLVMBuildZExt(self.e.builder, field_val, elt, "aext");
                            }
                        }
                    }
                } else if (type_kind == c.LLVMStructTypeKind) {
                    // Coerce struct field value to match declared field type
                    const n_elts = c.LLVMCountStructElementTypes(struct_ty);
                    if (n_elts > 0 and i < n_elts) {
                        const field_ty = c.LLVMStructGetTypeAtIndex(struct_ty, @intCast(i));
                        const val_ty = c.LLVMTypeOf(field_val);
                        if (val_ty != field_ty) {
                            field_val = self.e.coerceArg(field_val, field_ty);
                        }
                    }
                }
                result = c.LLVMBuildInsertValue(self.e.builder, result, field_val, @intCast(i), "si");
            }
        }
        self.e.mapRef(result);
    }

    /// A memory-resident aggregate built field by field in its own storage.
    fn emitResidentInit(self: Ops, ty: TypeId, llvm_ty: c.LLVMTypeRef, agg: Aggregate) void {
        const slot = self.e.residentSlot(ty);
        // An aggregate built from no fields is undefined, as `---` is.
        if (agg.fields.len == 0) self.e.undef_refs.put(self.e.ref_counter, {}) catch unreachable;
        const is_struct = c.LLVMGetTypeKind(llvm_ty) == c.LLVMStructTypeKind;
        for (agg.fields, 0..) |field_ref, i| {
            const field_ty = self.e.getRefIRType(field_ref) orelse continue;
            if (field_ty == .void or self.e.undef_refs.contains(field_ref.index())) continue;
            const slot_ty = if (is_struct) c.LLVMStructGetTypeAtIndex(llvm_ty, @intCast(i)) else c.LLVMGetElementType(llvm_ty);
            if (c.LLVMGetTypeKind(slot_ty) == c.LLVMArrayTypeKind and c.LLVMGetArrayLength2(slot_ty) == 0) continue;
            const addr = self.e.residentPartAddr(slot, llvm_ty, c.LLVMConstInt(self.e.cached_i64, i, 0));
            const val = self.e.resolveRef(field_ref);
            if (self.e.isMemoryResident(field_ty)) {
                self.e.copyBytes(addr, val, slot_ty, false);
            } else {
                _ = c.LLVMBuildStore(self.e.builder, self.e.coerceArg(val, slot_ty), addr);
            }
        }
        self.e.mapRef(slot);
    }

    pub fn emitStructGet(self: Ops, instruction: *const Inst, fa: FieldAccess) void {
        if (self.e.isMemoryResidentRef(fa.base)) {
            const base_llvm = self.e.toLLVMType(self.e.getRefIRType(fa.base).?);
            const addr = self.e.residentPartAddr(self.e.resolveRef(fa.base), base_llvm, c.LLVMConstInt(self.e.cached_i64, fa.field_index, 0));
            return self.e.mapRef(self.e.residentPart(addr, instruction.ty));
        }
        const base = self.e.resolveRef(fa.base);
        // Safety: null base means unresolved reference — emit undef
        if (base == null) {
            self.e.mapRef(self.e.undefOf(instruction.ty));
        } else {
            // Safety: check that base is an aggregate type (struct/array/vector), not scalar
            const base_ty = c.LLVMTypeOf(base);
            const base_ty_kind = c.LLVMGetTypeKind(base_ty);
            if (base_ty_kind == c.LLVMVectorTypeKind or base_ty_kind == c.LLVMScalableVectorTypeKind) {
                // Vector: use ExtractElement with an index
                const idx = c.LLVMConstInt(self.e.cached_i32, @intCast(fa.field_index), 0);
                const result = c.LLVMBuildExtractElement(self.e.builder, base, idx, "ve");
                self.e.mapRef(self.e.coerceArg(result, self.e.toLLVMType(instruction.ty)));
            } else if (base_ty_kind == c.LLVMStructTypeKind or base_ty_kind == c.LLVMArrayTypeKind) {
                // Validate field index is in bounds
                const n_fields = if (base_ty_kind == c.LLVMStructTypeKind) c.LLVMCountStructElementTypes(base_ty) else 0;
                // Check builder has valid insert point
                const insert_bb = c.LLVMGetInsertBlock(self.e.builder);
                if (insert_bb == null or (n_fields == 0 and base_ty_kind == c.LLVMStructTypeKind) or (n_fields > 0 and fa.field_index >= n_fields)) {
                    self.e.mapRef(self.e.undefOf(instruction.ty));
                } else {
                    const result = c.LLVMBuildExtractValue(self.e.builder, base, @intCast(fa.field_index), "sg");
                    self.e.mapRef(result);
                }
            } else {
                // Base is not an aggregate (e.g., placeholder undef of scalar type)
                self.e.mapRef(self.e.undefOf(instruction.ty));
            }
        }
    }

    pub fn emitStructGep(self: Ops, instruction: *const Inst, fa: FieldAccess) void {
        const base_ptr = self.e.resolveRef(fa.base);
        // Safety: verify base is a pointer before GEP
        const base_ty_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(base_ptr));
        if (base_ty_kind == c.LLVMPointerTypeKind) {
            const struct_llvm_ty = (if (fa.base_type) |bt|
                self.e.toLLVMType(self.e.resolveAggregate(bt))
            else
                self.e.resolveGepStructType(fa.base, instruction)) orelse {
                self.e.failGepTypeResolution("struct_gep", fa.base);
                return;
            };
            if (!LLVMEmitter.isGepAggregateLLVMType(struct_llvm_ty)) {
                self.e.failGepTypeResolution("struct_gep", fa.base);
                return;
            }
            const st_kind = c.LLVMGetTypeKind(struct_llvm_ty);
            if (st_kind == c.LLVMVectorTypeKind or st_kind == c.LLVMScalableVectorTypeKind) {
                // Vector lane address: GEP [0, lane] into the in-memory vector,
                // yielding a pointer to the lane element for a scalar store
                // (vector lane assignment). Mirrors how the read
                // path extracts a lane; here we address it for a store.
                var indices = [_]c.LLVMValueRef{
                    c.LLVMConstInt(self.e.cached_i64, 0, 0),
                    c.LLVMConstInt(self.e.cached_i64, @intCast(fa.field_index), 0),
                };
                const result = c.LLVMBuildGEP2(self.e.builder, struct_llvm_ty, base_ptr, &indices, 2, "vgep");
                self.e.mapRef(result);
            } else if (st_kind == c.LLVMStructTypeKind or st_kind == c.LLVMArrayTypeKind) {
                const result = c.LLVMBuildStructGEP2(self.e.builder, struct_llvm_ty, base_ptr, @intCast(fa.field_index), "gep");
                self.e.mapRef(result);
            } else {
                self.e.failGepTypeResolution("struct_gep", fa.base);
            }
        } else {
            self.e.failGepTypeResolution("struct_gep", fa.base);
        }
    }

    // ── Enum ops ─────────────────────────────────────────────

    /// The header word of `ty`, an enum or an error channel, that carries tag
    /// `tag`. An enum's holds the tag's storage word, every other bit clear.
    fn tagHeader(self: Ops, ty: TypeId, header_ty: c.LLVMTypeRef, tag: i64) c.LLVMValueRef {
        const word: u64 = switch (self.e.ir_mod.types.get(ty)) {
            .@"enum" => |e| self.e.ir_mod.types.tagStorageWord(e.tag_type, tag),
            else => @bitCast(tag),
        };
        return c.LLVMConstInt(header_ty, word, 0);
    }

    pub fn emitEnumInit(self: Ops, instruction: *const Inst, ei: EnumInit) void {
        if (ei.payload.isNone()) {
            // Simple enum (no payload) — just a tag integer
            const ty = self.e.toLLVMType(instruction.ty);
            const ty_kind = c.LLVMGetTypeKind(ty);
            if (ty_kind == c.LLVMIntegerTypeKind) {
                // Plain enum or builtin integer → integer constant
                self.e.mapRef(c.LLVMConstInt(ty, @bitCast(ei.tag), 0));
            } else if (self.e.isMemoryResident(instruction.ty)) {
                const slot = self.e.residentSlot(instruction.ty);
                const header_ty = c.LLVMStructGetTypeAtIndex(ty, 0);
                _ = c.LLVMBuildStore(self.e.builder, self.tagHeader(instruction.ty, header_ty, ei.tag), c.LLVMBuildStructGEP2(self.e.builder, ty, slot, 0, "ei.tagp"));
                self.e.mapRef(slot);
            } else if (ty_kind == c.LLVMStructTypeKind) {
                // Payload enum with no payload — header field 0 holds the tag
                const header_ty = c.LLVMStructGetTypeAtIndex(ty, 0);
                const tag_val = self.tagHeader(instruction.ty, header_ty, ei.tag);
                var result = c.LLVMGetUndef(ty);
                result = c.LLVMBuildInsertValue(self.e.builder, result, tag_val, 0, "ei.tag");
                self.e.mapRef(result);
            } else {
                self.e.mapRef(c.LLVMConstInt(self.e.cached_i64, @bitCast(ei.tag), 0));
            }
        } else if (self.e.ir_mod.types.isPayloadCarryingChannel(instruction.ty)) {
            const tag = c.LLVMConstInt(self.e.cached_i32, @bitCast(ei.tag), 0);
            self.e.mapRef(self.e.channelWithPayload(instruction.ty, tag, ei.payload));
        } else if (self.e.isMemoryResident(instruction.ty)) {
            const union_ty = self.e.toLLVMType(instruction.ty);
            const slot = self.e.residentSlot(instruction.ty);
            const header_ty = c.LLVMStructGetTypeAtIndex(union_ty, 0);
            _ = c.LLVMBuildStore(self.e.builder, self.tagHeader(instruction.ty, header_ty, ei.tag), c.LLVMBuildStructGEP2(self.e.builder, union_ty, slot, 0, "ei.tagp"));
            const payload_ptr = c.LLVMBuildStructGEP2(self.e.builder, union_ty, slot, 1, "ei.pp");
            if (self.e.getRefIRType(ei.payload)) |payload_ty| {
                if (self.e.isMemoryResident(payload_ty)) {
                    self.e.writeResident(payload_ptr, ei.payload, payload_ty);
                } else if (!self.e.undef_refs.contains(ei.payload.index())) {
                    _ = c.LLVMBuildStore(self.e.builder, self.e.resolveRef(ei.payload), payload_ptr);
                }
            }
            self.e.mapRef(slot);
        } else {
            // Payload enum with payload — { header, payload_bytes }
            const union_ty = self.e.toLLVMType(instruction.ty);
            const header_ty = c.LLVMStructGetTypeAtIndex(union_ty, 0);
            const tag_val = self.tagHeader(instruction.ty, header_ty, ei.tag);
            const payload_val = self.e.resolveRef(ei.payload);

            // alloca union, store tag, bitcast payload area, store payload
            const tmp = self.e.buildEntryAlloca(union_ty, "ei.tmp");
            // Store tag at field 0
            const tag_ptr = c.LLVMBuildStructGEP2(self.e.builder, union_ty, tmp, 0, "ei.tagp");
            _ = c.LLVMBuildStore(self.e.builder, tag_val, tag_ptr);
            // Store payload at field 1 (bitcast the byte array to payload type)
            const payload_ptr = c.LLVMBuildStructGEP2(self.e.builder, union_ty, tmp, 1, "ei.pp");
            const payload_typed_ptr = c.LLVMBuildBitCast(self.e.builder, payload_ptr, self.e.cached_ptr, "ei.pcast");
            _ = c.LLVMBuildStore(self.e.builder, payload_val, payload_typed_ptr);
            // Load the whole union value
            self.e.mapRef(c.LLVMBuildLoad2(self.e.builder, union_ty, tmp, "ei.val"));
        }
    }

    pub fn emitEnumTag(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        if (self.e.isMemoryResidentRef(un.operand)) {
            const agg = self.e.toLLVMType(self.e.getRefIRType(un.operand).?);
            const header_ty = c.LLVMStructGetTypeAtIndex(agg, 0);
            var tag = c.LLVMBuildLoad2(self.e.builder, header_ty, c.LLVMBuildStructGEP2(self.e.builder, agg, self.e.resolveRef(un.operand), 0, "etag.p"), "etag");
            const target_ty = self.e.toLLVMType(instruction.ty);
            if (c.LLVMGetIntTypeWidth(target_ty) < c.LLVMGetIntTypeWidth(header_ty)) tag = c.LLVMBuildTrunc(self.e.builder, tag, target_ty, "etag.trunc");
            return self.e.mapRef(tag);
        }
        const val = self.e.resolveRef(un.operand);
        // Check if this is a plain enum (integer) or payload enum (struct with tag at 0)
        const val_ty = c.LLVMTypeOf(val);
        const kind = c.LLVMGetTypeKind(val_ty);
        if (kind == c.LLVMStructTypeKind) {
            // Payload enum — extract field 0 (tag)
            var tag = c.LLVMBuildExtractValue(self.e.builder, val, 0, "etag");
            // Truncate to declared tag width if needed (e.g. i64 → i32 for u32 tags)
            // This is essential for FFI unions where the i64 tag slot contains
            // a smaller tag + uninitialized padding (e.g. SDL_Event's u32 type + u32 reserved)
            const target_ty = self.e.toLLVMType(instruction.ty);
            const extracted_bits = c.LLVMGetIntTypeWidth(c.LLVMTypeOf(tag));
            const target_bits = c.LLVMGetIntTypeWidth(target_ty);
            if (target_bits < extracted_bits) {
                tag = c.LLVMBuildTrunc(self.e.builder, tag, target_ty, "etag.trunc");
            }
            self.e.mapRef(tag);
        } else {
            // Plain enum — the value IS the tag
            self.e.mapRef(val);
        }
    }

    pub fn emitEnumPayload(self: Ops, instruction: *const Inst, fa: FieldAccess) void {
        if (self.e.isMemoryResidentRef(fa.base)) {
            const agg = self.e.toLLVMType(self.e.getRefIRType(fa.base).?);
            const area = c.LLVMBuildStructGEP2(self.e.builder, agg, self.e.resolveRef(fa.base), 1, "ep.pp");
            return self.e.mapRef(self.e.residentPart(area, instruction.ty));
        }
        const base = self.e.resolveRef(fa.base);
        if (self.e.getRefIRType(fa.base)) |base_ir_ty| {
            if (self.e.ir_mod.types.isPayloadCarryingChannel(base_ir_ty)) {
                self.e.mapRef(self.e.channelPayload(base_ir_ty, base, self.e.toLLVMType(instruction.ty)));
                return;
            }
        }
        const result_ty = self.e.toLLVMType(instruction.ty);
        const base_ty = c.LLVMTypeOf(base);
        const base_kind = c.LLVMGetTypeKind(base_ty);
        if (base_kind == c.LLVMStructTypeKind) {
            // Payload enum: alloca, store, GEP field 1 (payload area), bitcast, load
            const tmp = self.e.buildEntryAlloca(base_ty, "ep.tmp");
            _ = c.LLVMBuildStore(self.e.builder, base, tmp);
            const payload_ptr = c.LLVMBuildStructGEP2(self.e.builder, base_ty, tmp, 1, "ep.pp");
            const typed_ptr = c.LLVMBuildBitCast(self.e.builder, payload_ptr, self.e.cached_ptr, "ep.cast");
            self.e.mapRef(c.LLVMBuildLoad2(self.e.builder, result_ty, typed_ptr, "ep.val"));
        } else {
            self.e.mapRef(c.LLVMGetUndef(result_ty));
        }
    }

    // ── Union ops ────────────────────────────────────────────
    /// Whether the members of `agg` overlay its payload area at field 1, as a
    /// payload enum's do, rather than its whole storage, as a union's do.
    fn membersInPayloadArea(self: Ops, agg: TypeId) bool {
        const table = &self.e.ir_mod.types;
        return table.get(table.canonicalType(agg)) == .@"enum";
    }

    pub fn emitUnionGet(self: Ops, instruction: *const Inst, fa: FieldAccess) void {
        const agg_ir = self.e.getRefIRType(fa.base).?;
        if (self.e.isMemoryResidentRef(fa.base)) {
            const agg = self.e.toLLVMType(agg_ir);
            const storage = self.e.resolveRef(fa.base);
            const member = if (self.membersInPayloadArea(agg_ir))
                c.LLVMBuildStructGEP2(self.e.builder, agg, storage, 1, "ug.pp")
            else
                storage;
            return self.e.mapRef(self.e.residentPart(member, instruction.ty));
        }
        const base = self.e.resolveRef(fa.base);
        const result_ty = self.e.toLLVMType(instruction.ty);
        // Union field access: reinterpret the union's data area as the target type
        const base_ty = c.LLVMTypeOf(base);
        if (self.membersInPayloadArea(agg_ir)) {
            // Payload enum { header, payload_bytes } — access payload at field 1
            const tmp = self.e.buildEntryAlloca(base_ty, "ug.tmp");
            _ = c.LLVMBuildStore(self.e.builder, base, tmp);
            const payload_ptr = c.LLVMBuildStructGEP2(self.e.builder, base_ty, tmp, 1, "ug.pp");
            self.e.mapRef(c.LLVMBuildLoad2(self.e.builder, result_ty, payload_ptr, "ug.val"));
        } else {
            // Union — alloca, store, reinterpret-load
            const tmp = self.e.buildEntryAlloca(base_ty, "ug.tmp");
            const dl = c.LLVMGetModuleDataLayout(self.e.llvm_module);
            c.LLVMSetAlignment(tmp, @max(c.LLVMABIAlignmentOfType(dl, base_ty), c.LLVMABIAlignmentOfType(dl, result_ty)));
            _ = c.LLVMBuildStore(self.e.builder, base, tmp);
            self.e.mapRef(c.LLVMBuildLoad2(self.e.builder, result_ty, tmp, "ug.val"));
        }
    }

    pub fn emitUnionGep(self: Ops, instruction: *const Inst, fa: FieldAccess) void {
        const base_ptr = self.e.resolveRef(fa.base);
        const base_ty_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(base_ptr));
        if (base_ty_kind == c.LLVMPointerTypeKind) {
            const union_llvm_ty = (if (fa.base_type) |bt|
                self.e.toLLVMType(self.e.resolveAggregate(bt))
            else
                self.e.resolveGepStructType(fa.base, instruction)) orelse {
                self.e.failGepTypeResolution("union_gep", fa.base);
                return;
            };
            if (!LLVMEmitter.isGepAggregateLLVMType(union_llvm_ty)) {
                self.e.failGepTypeResolution("union_gep", fa.base);
                return;
            }
            const agg_ir = self.e.resolveAggregate(fa.base_type orelse self.e.getRefIRType(fa.base).?);
            if (self.membersInPayloadArea(agg_ir)) {
                // Payload enum — payload is at field 1
                const payload_ptr = c.LLVMBuildStructGEP2(self.e.builder, union_llvm_ty, base_ptr, 1, "ugep.pp");
                self.e.mapRef(payload_ptr);
            } else {
                // Union — data starts at offset 0
                self.e.mapRef(base_ptr);
            }
        } else {
            self.e.failGepTypeResolution("union_gep", fa.base);
        }
    }

    // ── Array/Slice ops ───────────────────────────────────────
    pub fn emitIndexGet(self: Ops, instruction: *const Inst, bin: BinOp) void {
        if (instruction.ty == .void) {
            self.e.mapRef(c.LLVMGetUndef(self.e.cached_i64));
            return;
        }
        const base = self.e.resolveRef(bin.lhs);
        const idx = self.e.resolveRef(bin.rhs);
        if (self.e.isMemoryResidentRef(bin.lhs)) {
            const agg = self.e.toLLVMType(self.e.getRefIRType(bin.lhs).?);
            return self.e.mapRef(self.e.residentPart(self.e.residentPartAddr(base, agg, idx), instruction.ty));
        }
        const base_ty = c.LLVMTypeOf(base);
        const kind = c.LLVMGetTypeKind(base_ty);
        if (kind == c.LLVMVectorTypeKind or kind == c.LLVMScalableVectorTypeKind) {
            // Vector — use extractelement
            // Coerce index to i32 if needed
            const idx32 = self.e.coerceArg(idx, self.e.cached_i32);
            const lane = c.LLVMBuildExtractElement(self.e.builder, base, idx32, "ve");
            self.e.mapRef(self.e.coerceArg(lane, self.e.toLLVMType(instruction.ty)));
        } else if (kind == c.LLVMArrayTypeKind) {
            // Fixed-size array value — alloca, store, GEP, load
            const tmp = self.e.buildEntryAlloca(base_ty, "ig.tmp");
            _ = c.LLVMBuildStore(self.e.builder, base, tmp);
            const elem_ty = self.e.toLLVMType(instruction.ty);
            var indices = [_]c.LLVMValueRef{ c.LLVMConstInt(self.e.cached_i64, 0, 0), idx };
            const ptr = c.LLVMBuildGEP2(self.e.builder, base_ty, tmp, &indices, 2, "ig.ptr");
            self.e.mapRef(c.LLVMBuildLoad2(self.e.builder, elem_ty, ptr, "ig.val"));
        } else if (kind == c.LLVMPointerTypeKind) {
            // Pointer (many-pointer or raw ptr) — GEP + load
            const elem_ty = self.e.toLLVMType(instruction.ty);
            var indices = [_]c.LLVMValueRef{idx};
            const ptr = c.LLVMBuildGEP2(self.e.builder, elem_ty, base, &indices, 1, "ig.ptr");
            self.e.mapRef(self.buildLoad(instruction.ty, ptr, "ig.val", false));
        } else if (kind == c.LLVMStructTypeKind) {
            // Slice/string {ptr, len} — extract ptr, GEP, load
            const data = c.LLVMBuildExtractValue(self.e.builder, base, 0, "ig.data");
            const elem_ty = self.e.toLLVMType(instruction.ty);
            var indices = [_]c.LLVMValueRef{idx};
            const ptr = c.LLVMBuildGEP2(self.e.builder, elem_ty, data, &indices, 1, "ig.ptr");
            self.e.mapRef(self.buildLoad(instruction.ty, ptr, "ig.val", false));
        } else {
            // Non-aggregate base (lowering error) — emit undef
            self.e.mapRef(self.e.undefOf(instruction.ty));
        }
    }

    pub fn emitIndexGep(self: Ops, instruction: *const Inst, bin: BinOp) void {
        const base = self.e.resolveRef(bin.lhs);
        const idx = self.e.resolveRef(bin.rhs);
        if (self.e.isMemoryResidentRef(bin.lhs)) {
            const arr_ty = self.e.getRefIRType(bin.lhs).?;
            const agg = self.e.toLLVMType(arr_ty);
            var indices = [_]c.LLVMValueRef{ c.LLVMConstInt(self.e.cached_i64, 0, 0), idx };
            return self.e.mapRef(c.LLVMBuildGEP2(self.e.builder, agg, self.residentCopy(base, arr_ty), &indices, 2, "igp.ptr"));
        }
        const base_ty = c.LLVMTypeOf(base);
        const kind = c.LLVMGetTypeKind(base_ty);
        if (kind == c.LLVMArrayTypeKind) {
            // Fixed-size array value — alloca, store, GEP
            const tmp = self.e.buildEntryAlloca(base_ty, "igp.tmp");
            _ = c.LLVMBuildStore(self.e.builder, base, tmp);
            var indices = [_]c.LLVMValueRef{ c.LLVMConstInt(self.e.cached_i64, 0, 0), idx };
            self.e.mapRef(c.LLVMBuildGEP2(self.e.builder, base_ty, tmp, &indices, 2, "igp.ptr"));
        } else if (kind == c.LLVMPointerTypeKind) {
            // Pointer — GEP with proper element type
            const gep_elem = blk: {
                // instruction.ty is the result type (ptr to element)
                // Resolve the pointee type for the GEP element size
                const info = self.e.ir_mod.types.get(instruction.ty);
                break :blk switch (info) {
                    .pointer => |p| self.e.fieldLLVMType(p.pointee),
                    .many_pointer => |p| self.e.fieldLLVMType(p.element),
                    else => self.e.cached_i8, // fallback
                };
            };
            var indices = [_]c.LLVMValueRef{idx};
            self.e.mapRef(c.LLVMBuildGEP2(self.e.builder, gep_elem, base, &indices, 1, "igp.ptr"));
        } else if (kind == c.LLVMStructTypeKind) {
            // Slice/string {ptr, len} — extract ptr, GEP with proper element type
            const data = c.LLVMBuildExtractValue(self.e.builder, base, 0, "igp.data");
            const gep_elem = blk: {
                const info = self.e.ir_mod.types.get(instruction.ty);
                break :blk switch (info) {
                    .pointer => |p| self.e.fieldLLVMType(p.pointee),
                    .many_pointer => |p| self.e.fieldLLVMType(p.element),
                    else => self.e.cached_i8,
                };
            };
            var indices = [_]c.LLVMValueRef{idx};
            self.e.mapRef(c.LLVMBuildGEP2(self.e.builder, gep_elem, data, &indices, 1, "igp.ptr"));
        } else {
            self.e.mapRef(c.LLVMGetUndef(self.e.cached_ptr));
        }
    }

    /// Storage of its own holding a copy of the memory-resident `ty` value at
    /// `val`, for an address writes may go through: a constant is already
    /// storage that is never written.
    fn residentCopy(self: Ops, val: c.LLVMValueRef, ty: TypeId) c.LLVMValueRef {
        if (c.LLVMIsAGlobalVariable(val) != null) return val;
        const slot = self.e.residentSlot(ty);
        self.e.copyResident(slot, val, ty);
        return slot;
    }

    /// The written N of an array-typed ref, which `[N:X]T`'s storage exceeds by
    /// the terminator. Null when the ref's IR type is not an array — a union
    /// and a payload-carrying error set also lower to LLVM array shapes.
    fn writtenArrayLen(self: Ops, operand: Ref) ?u64 {
        const ty = self.e.getRefIRType(operand) orelse return null;
        if (ty.isBuiltin()) return null;
        const info = self.e.ir_mod.types.get(ty);
        return if (info == .array) info.array.length else null;
    }

    pub fn emitLength(self: Ops, un: UnaryOp) void {
        const val = self.e.resolveRef(un.operand);
        const val_ty = if (self.e.isMemoryResidentRef(un.operand)) self.e.toLLVMType(self.e.getRefIRType(un.operand).?) else c.LLVMTypeOf(val);
        const kind = c.LLVMGetTypeKind(val_ty);
        if (kind == c.LLVMArrayTypeKind) {
            const len = self.writtenArrayLen(un.operand) orelse c.LLVMGetArrayLength2(val_ty);
            self.e.mapRef(c.LLVMConstInt(self.e.cached_i64, len, 0));
        } else if (kind == c.LLVMVectorTypeKind or kind == c.LLVMScalableVectorTypeKind) {
            // SIMD vector: .len is the lane count, a compile-time constant.
            const lanes = c.LLVMGetVectorSize(val_ty);
            self.e.mapRef(c.LLVMConstInt(self.e.cached_i64, lanes, 0));
        } else if (kind == c.LLVMStructTypeKind) {
            // Slice/string {ptr, len} — extract field 1 (len)
            self.e.mapRef(c.LLVMBuildExtractValue(self.e.builder, val, 1, "len"));
        } else {
            self.e.mapRef(c.LLVMGetUndef(self.e.cached_i64));
        }
    }

    pub fn emitDataPtr(self: Ops, un: UnaryOp) void {
        const val = self.e.resolveRef(un.operand);
        if (self.e.isMemoryResidentRef(un.operand)) {
            return self.e.mapRef(self.residentCopy(val, self.e.getRefIRType(un.operand).?));
        }
        const val_ty = c.LLVMTypeOf(val);
        const kind = c.LLVMGetTypeKind(val_ty);
        if (kind == c.LLVMStructTypeKind) {
            self.e.mapRef(c.LLVMBuildExtractValue(self.e.builder, val, 0, "dptr"));
        } else if (kind == c.LLVMArrayTypeKind) {
            self.e.mapRef(self.e.arrayStorageAddress(val, val_ty));
        } else {
            self.e.mapRef(c.LLVMGetUndef(self.e.cached_ptr));
        }
    }

    /// Fit an `i64` length into the length word of the fat pointer `slice_ty`
    /// declares — `{ptr, i64}` for `[]T` / `string`, `{ptr, Len}` for a
    /// `@Slice(T, Len)`.
    fn fitLenWord(self: Ops, slice_ty: TypeId, len: c.LLVMValueRef) c.LLVMValueRef {
        const want = self.e.toLLVMType(self.e.ir_mod.types.lenTypeOf(slice_ty));
        const have = c.LLVMTypeOf(len);
        if (have == want) return len;
        const wbits = c.LLVMGetIntTypeWidth(want);
        const hbits = c.LLVMGetIntTypeWidth(have);
        if (wbits < hbits) return c.LLVMBuildTrunc(self.e.builder, len, want, "ss.len.tr");
        return c.LLVMBuildSExt(self.e.builder, len, want, "ss.len.ext");
    }

    pub fn emitSubslice(self: Ops, instruction: *const Inst, ss: Subslice) void {
        const base = self.e.resolveRef(ss.base);
        var lo = self.e.resolveRef(ss.lo);
        var hi = self.e.resolveRef(ss.hi);
        // Normalize lo/hi to i64 for consistent arithmetic (indices are unsigned)
        if (c.LLVMTypeOf(lo) != self.e.cached_i64) {
            lo = c.LLVMBuildZExt(self.e.builder, lo, self.e.cached_i64, "ss.lo64");
        }
        if (c.LLVMTypeOf(hi) != self.e.cached_i64) {
            hi = c.LLVMBuildZExt(self.e.builder, hi, self.e.cached_i64, "ss.hi64");
        }
        const resident = self.e.isMemoryResidentRef(ss.base);
        const base_ty = if (resident) self.e.toLLVMType(self.e.getRefIRType(ss.base).?) else c.LLVMTypeOf(base);
        const base_kind = c.LLVMGetTypeKind(base_ty);
        const slice_ty = self.e.toLLVMType(instruction.ty);
        // Resolve element type from the result slice type for correct GEP stride
        const elem_ty = blk: {
            const info = self.e.ir_mod.types.get(instruction.ty);
            break :blk switch (info) {
                .slice => |s| self.e.fieldLLVMType(s.element),
                else => self.e.cached_i8,
            };
        };
        if (base_kind == c.LLVMStructTypeKind) {
            // Slice/string: extract data ptr, GEP by lo
            const data = c.LLVMBuildExtractValue(self.e.builder, base, 0, "ss.data");
            var lo_indices = [_]c.LLVMValueRef{lo};
            const new_ptr = c.LLVMBuildGEP2(self.e.builder, elem_ty, data, &lo_indices, 1, "ss.ptr");
            const new_len = self.fitLenWord(instruction.ty, c.LLVMBuildSub(self.e.builder, hi, lo, "ss.len"));
            var result = c.LLVMGetUndef(slice_ty);
            result = c.LLVMBuildInsertValue(self.e.builder, result, new_ptr, 0, "ss.wptr");
            result = c.LLVMBuildInsertValue(self.e.builder, result, new_len, 1, "ss.wlen");
            self.e.mapRef(result);
        } else if (base_kind == c.LLVMArrayTypeKind) {
            // Array: alloca, GEP to element at lo, compute len
            const tmp = if (resident) self.residentCopy(base, self.e.getRefIRType(ss.base).?) else self.e.buildEntryAlloca(base_ty, "ss.arr");
            if (!resident) _ = c.LLVMBuildStore(self.e.builder, base, tmp);
            var indices = [_]c.LLVMValueRef{ c.LLVMConstInt(self.e.cached_i64, 0, 0), lo };
            const new_ptr = c.LLVMBuildGEP2(self.e.builder, base_ty, tmp, &indices, 2, "ss.ptr");
            const new_len = self.fitLenWord(instruction.ty, c.LLVMBuildSub(self.e.builder, hi, lo, "ss.len"));
            var result = c.LLVMGetUndef(slice_ty);
            result = c.LLVMBuildInsertValue(self.e.builder, result, new_ptr, 0, "ss.wptr");
            result = c.LLVMBuildInsertValue(self.e.builder, result, new_len, 1, "ss.wlen");
            self.e.mapRef(result);
        } else if (base_kind == c.LLVMPointerTypeKind) {
            // Many-pointer `[*]T` (or a raw `*T`): the base value IS the data
            // pointer — GEP by `lo` for the new start, `len = hi - lo`. The
            // caller supplies the bound via `hi`; no length is read from the
            // unbounded pointer.
            var lo_indices = [_]c.LLVMValueRef{lo};
            const new_ptr = c.LLVMBuildGEP2(self.e.builder, elem_ty, base, &lo_indices, 1, "ss.ptr");
            const new_len = self.fitLenWord(instruction.ty, c.LLVMBuildSub(self.e.builder, hi, lo, "ss.len"));
            var result = c.LLVMGetUndef(slice_ty);
            result = c.LLVMBuildInsertValue(self.e.builder, result, new_ptr, 0, "ss.wptr");
            result = c.LLVMBuildInsertValue(self.e.builder, result, new_len, 1, "ss.wlen");
            self.e.mapRef(result);
        } else {
            self.e.mapRef(c.LLVMGetUndef(slice_ty));
        }
    }

    pub fn emitArrayToSlice(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const arr = self.e.resolveRef(un.operand);
        const resident = self.e.isMemoryResidentRef(un.operand);
        const arr_ty = if (resident) self.e.toLLVMType(self.e.getRefIRType(un.operand).?) else c.LLVMTypeOf(arr);
        const arr_kind = c.LLVMGetTypeKind(arr_ty);
        if (arr_kind == c.LLVMArrayTypeKind) {
            const len = self.writtenArrayLen(un.operand) orelse c.LLVMGetArrayLength2(arr_ty);
            const tmp = if (resident) self.residentCopy(arr, self.e.getRefIRType(un.operand).?) else self.e.buildEntryAlloca(arr_ty, "a2s.tmp");
            if (!resident) _ = c.LLVMBuildStore(self.e.builder, arr, tmp);
            var indices = [_]c.LLVMValueRef{ c.LLVMConstInt(self.e.cached_i64, 0, 0), c.LLVMConstInt(self.e.cached_i64, 0, 0) };
            const elem_ptr = c.LLVMBuildGEP2(self.e.builder, arr_ty, tmp, &indices, 2, "a2s.ptr");
            const slice_ty = self.e.toLLVMType(instruction.ty);
            var result = c.LLVMGetUndef(slice_ty);
            result = c.LLVMBuildInsertValue(self.e.builder, result, elem_ptr, 0, "a2s.wptr");
            const len_word_ty = self.e.toLLVMType(self.e.ir_mod.types.lenTypeOf(instruction.ty));
            const len_val = c.LLVMConstInt(len_word_ty, len, 0);
            result = c.LLVMBuildInsertValue(self.e.builder, result, len_val, 1, "a2s.wlen");
            self.e.mapRef(result);
        } else {
            self.e.mapRef(self.e.undefOf(instruction.ty));
        }
    }

    // ── Optional ops ─────────────────────────────────────────

    /// How the `?T` at `opt_ty` marks null. The LLVM shape cannot answer — a
    /// narrow-length slice header is itself a `{ptr, i1}`.
    fn optionalShape(self: Ops, opt_ty: ?TypeId) ir_types.OptionalShape {
        const ty = opt_ty orelse return .flag;
        if (ty.isBuiltin()) return .flag;
        const info = self.e.ir_mod.types.get(ty);
        if (info != .optional) return .flag;
        return self.e.ir_mod.types.optionalShape(info.optional.child);
    }

    /// The presence test of a pointer-word optional: its leading pointer
    /// word, which is the whole value when the child is one word wide.
    fn sentinelPresent(self: Ops, val: c.LLVMValueRef, name: [*c]const u8) c.LLVMValueRef {
        const lead = if (c.LLVMGetTypeKind(c.LLVMTypeOf(val)) == c.LLVMStructTypeKind)
            c.LLVMBuildExtractValue(self.e.builder, val, 0, "os.lead")
        else
            val;
        return c.LLVMBuildICmp(self.e.builder, c.LLVMIntNE, lead, c.LLVMConstNull(c.LLVMTypeOf(lead)), name);
    }

    /// The presence test of a `.slice` optional: a non-null pointer, or a
    /// length with its high bit clear.
    fn slicePresent(self: Ops, val: c.LLVMValueRef, name: [*c]const u8) c.LLVMValueRef {
        const ptr = c.LLVMBuildExtractValue(self.e.builder, val, 0, "os.ptr");
        const len = c.LLVMBuildExtractValue(self.e.builder, val, 1, "os.len");
        const has_ptr = c.LLVMBuildICmp(self.e.builder, c.LLVMIntNE, ptr, c.LLVMConstNull(c.LLVMTypeOf(ptr)), "os.nn");
        const len_clear = c.LLVMBuildICmp(self.e.builder, c.LLVMIntSGE, len, c.LLVMConstNull(c.LLVMTypeOf(len)), "os.clear");
        return c.LLVMBuildOr(self.e.builder, has_ptr, len_clear, name);
    }

    fn highBitPresent(self: Ops, val: c.LLVMValueRef, name: [*c]const u8) c.LLVMValueRef {
        return c.LLVMBuildICmp(self.e.builder, c.LLVMIntSGE, val, c.LLVMConstNull(c.LLVMTypeOf(val)), name);
    }

    fn highBitPayload(self: Ops, opt_ty: TypeId, val: c.LLVMValueRef) c.LLVMValueRef {
        const child = self.e.ir_mod.types.get(opt_ty).optional.child;
        return c.LLVMBuildTrunc(self.e.builder, val, self.e.toLLVMType(child), "oh.payload");
    }

    pub fn emitOptionalWrap(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const val = self.e.resolveRef(un.operand);
        const opt_ty = self.e.toLLVMType(instruction.ty);
        switch (self.optionalShape(instruction.ty)) {
            .pointer_word, .slice => return self.e.mapRef(val),
            .high_bit => return self.e.mapRef(c.LLVMBuildZExt(self.e.builder, val, opt_ty, "ow.word")),
            .flag => {},
        }
        if (self.e.isMemoryResident(instruction.ty)) {
            const slot = self.e.residentSlot(instruction.ty);
            const payload = c.LLVMBuildStructGEP2(self.e.builder, opt_ty, slot, 0, "ow.val");
            const child_ty = self.e.ir_mod.types.get(instruction.ty).optional.child;
            if (self.e.isMemoryResident(child_ty)) {
                self.e.writeResident(payload, un.operand, child_ty);
            } else if (child_ty != .void) {
                _ = c.LLVMBuildStore(self.e.builder, self.e.coerceArg(val, c.LLVMStructGetTypeAtIndex(opt_ty, 0)), payload);
            }
            _ = c.LLVMBuildStore(self.e.builder, c.LLVMConstInt(self.e.cached_i1, 1, 0), c.LLVMBuildStructGEP2(self.e.builder, opt_ty, slot, 1, "ow.has"));
            return self.e.mapRef(slot);
        }
        const inner_ty = c.LLVMStructGetTypeAtIndex(opt_ty, 0);
        var result = c.LLVMGetUndef(opt_ty);
        result = c.LLVMBuildInsertValue(self.e.builder, result, self.e.coerceArg(val, inner_ty), 0, "ow.val");
        result = c.LLVMBuildInsertValue(self.e.builder, result, c.LLVMConstInt(self.e.cached_i1, 1, 0), 1, "ow.has");
        self.e.mapRef(result);
    }

    /// The payload and the presence flag of a memory-resident `?T` at `val`.
    fn residentOptional(self: Ops, val: c.LLVMValueRef, opt_ty: TypeId) struct { c.LLVMValueRef, c.LLVMValueRef } {
        const llvm_ty = self.e.toLLVMType(opt_ty);
        const child_ty = self.e.ir_mod.types.get(opt_ty).optional.child;
        const has = c.LLVMBuildLoad2(self.e.builder, self.e.cached_i1, c.LLVMBuildStructGEP2(self.e.builder, llvm_ty, val, 1, "oh.p"), "oh.has");
        return .{ self.e.residentPart(c.LLVMBuildStructGEP2(self.e.builder, llvm_ty, val, 0, "ou.p"), child_ty), has };
    }

    pub fn emitOptionalUnwrap(self: Ops, un: UnaryOp) void {
        const val = self.e.resolveRef(un.operand);
        const opt_ty = self.e.getRefIRType(un.operand);
        if (self.e.isMemoryResidentRef(un.operand)) return self.e.mapRef(self.residentOptional(val, opt_ty.?)[0]);
        self.e.mapRef(switch (self.optionalShape(opt_ty)) {
            .pointer_word, .slice => val,
            .high_bit => self.highBitPayload(opt_ty.?, val),
            .flag => c.LLVMBuildExtractValue(self.e.builder, val, 0, "ou.val"),
        });
    }

    pub fn emitOptionalHasValue(self: Ops, un: UnaryOp) void {
        const val = self.e.resolveRef(un.operand);
        if (self.e.isMemoryResidentRef(un.operand)) return self.e.mapRef(self.residentOptional(val, self.e.getRefIRType(un.operand).?)[1]);
        self.e.mapRef(switch (self.optionalShape(self.e.getRefIRType(un.operand))) {
            .pointer_word => self.sentinelPresent(val, "oh.nn"),
            .high_bit => self.highBitPresent(val, "oh.clear"),
            .slice => self.slicePresent(val, "oh.slice"),
            .flag => c.LLVMBuildExtractValue(self.e.builder, val, 1, "oh.has"),
        });
    }

    pub fn emitOptionalCoalesce(self: Ops, bin: BinOp) void {
        // a ?? b — if a has value, use a's value; otherwise use b
        const a = self.e.resolveRef(bin.lhs);
        var b_val = self.e.resolveRef(bin.rhs);
        const opt_ty = self.e.getRefIRType(bin.lhs);
        const has, const unwrapped = if (self.e.isMemoryResidentRef(bin.lhs)) blk: {
            const payload, const present = self.residentOptional(a, opt_ty.?);
            break :blk .{ present, payload };
        } else switch (self.optionalShape(opt_ty)) {
            .pointer_word => .{ self.sentinelPresent(a, "oc.nn"), a },
            .high_bit => .{ self.highBitPresent(a, "oc.clear"), self.highBitPayload(opt_ty.?, a) },
            .slice => .{ self.slicePresent(a, "oc.slice"), a },
            .flag => .{
                c.LLVMBuildExtractValue(self.e.builder, a, 1, "oc.has"),
                c.LLVMBuildExtractValue(self.e.builder, a, 0, "oc.val"),
            },
        };
        const uw_ty = c.LLVMTypeOf(unwrapped);
        if (uw_ty != c.LLVMTypeOf(b_val)) b_val = self.e.coerceArg(b_val, uw_ty);
        self.e.mapRef(c.LLVMBuildSelect(self.e.builder, has, unwrapped, b_val, "oc.sel"));
    }

    // ── Terminators ────────────────────────────────────────
    pub fn emitRet(self: Ops, un: UnaryOp) void {
        var val = self.e.resolveRef(un.operand);
        const func = &self.e.ir_mod.functions.items[self.e.current_func_idx];
        // Failable main: wrap the return in the entry-point reporter —
        // exit 0 (or the value) on success, else print the
        // trace + tag to stderr and exit 1 — instead of returning the
        // tag/tuple as the raw exit code. Two shapes:
        //   `-> !`        → `val` is the bare u32 error tag.
        //   `-> (int, !)` → `val` is a `{value, tag}` tuple; extract both.
        if (self.e.current_func_is_main) {
            const rinfo = self.e.ir_mod.types.get(func.ret);
            if (rinfo == .@"error") {
                self.e.emitFailableMainRet(null, val, func.ret);
                self.e.advanceRefCounter();
                return;
            }
            if (rinfo == .failable and self.e.ir_mod.types.failableValueSlotCount(rinfo.failable) == 1) {
                const value = c.LLVMBuildExtractValue(self.e.builder, val, 0, "main.ret.val");
                const tag = c.LLVMBuildExtractValue(self.e.builder, val, 1, "main.ret.tag");
                self.e.emitFailableMainRet(value, tag, rinfo.failable.err);
                self.e.advanceRefCounter();
                return;
            }
        }
        // sret-shaped function: declared return-type-in-IR is
        // the struct, but the LLVM signature is void with a
        // prepended ptr sret param. Write the value through
        // the sret slot and emit ret void.
        const c_abi = self.e.cAbiOf(func.call_conv, func.is_extern);
        if (!self.e.current_func_is_main and self.e.returnsThroughSret(func.ret, c_abi, func.is_extern)) {
            const llvm_func2 = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(self.e.builder));
            const sret_ptr = c.LLVMGetParam(llvm_func2, 0);
            if (self.e.isMemoryResident(func.ret)) {
                self.e.writeResident(sret_ptr, un.operand, func.ret);
            } else {
                _ = c.LLVMBuildStore(self.e.builder, val, sret_ptr);
            }
            _ = c.LLVMBuildRetVoid(self.e.builder);
            self.e.advanceRefCounter();
            return;
        }
        // Coerce return value to match the function's LLVM return type
        const llvm_func = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(self.e.builder));
        const fn_ty = c.LLVMGlobalGetValueType(llvm_func);
        const expected_ret = c.LLVMGetReturnType(fn_ty);
        val = self.e.coerceArg(val, expected_ret);
        // If coercion didn't fix the type (e.g. dead comptime function),
        // emit undef of the correct type to avoid LLVM verification error
        if (c.LLVMTypeOf(val) != expected_ret) {
            val = c.LLVMGetUndef(expected_ret);
        }
        _ = c.LLVMBuildRet(self.e.builder, val);
        self.e.advanceRefCounter();
    }

    pub fn emitRetVoid(self: Ops) void {
        if (self.e.current_func_is_main) {
            // main must return i32 0 for JIT
            _ = c.LLVMBuildRet(self.e.builder, c.LLVMConstInt(self.e.cached_i32, 0, 0));
        } else {
            _ = c.LLVMBuildRetVoid(self.e.builder);
        }
        self.e.advanceRefCounter();
    }

    pub fn emitUnreachable(self: Ops) void {
        _ = c.LLVMBuildUnreachable(self.e.builder);
        self.e.advanceRefCounter();
    }

    pub fn emitBr(self: Ops, branch: Branch, func_idx: u32) void {
        const target = self.e.getBlock(func_idx, branch.target);
        _ = c.LLVMBuildBr(self.e.builder, target);
        self.e.advanceRefCounter();
    }

    pub fn emitCondBr(self: Ops, cbr: CondBranch, func_idx: u32) void {
        var cond = self.e.channelTag(self.e.resolveRef(cbr.cond), self.e.getRefIRType(cbr.cond));
        const then_bb = self.e.getBlock(func_idx, cbr.then_target);
        const else_bb = self.e.getBlock(func_idx, cbr.else_target);
        // Coerce condition to i1 if needed (e.g., loaded bool stored as i64)
        const cond_ty = c.LLVMTypeOf(cond);
        const cond_kind = c.LLVMGetTypeKind(cond_ty);
        if (cond_ty != self.e.cached_i1) {
            if (cond_kind == c.LLVMPointerTypeKind) {
                cond = c.LLVMBuildICmp(self.e.builder, c.LLVMIntNE, cond, c.LLVMConstNull(cond_ty), "tobool");
            } else if (cond_kind == c.LLVMIntegerTypeKind) {
                cond = c.LLVMBuildICmp(self.e.builder, c.LLVMIntNE, cond, c.LLVMConstInt(cond_ty, 0, 0), "tobool");
            } else {
                // UNREACHABLE backend tripwire. A condBr condition must be i1,
                // an integer, or a pointer. Anything else (a struct — e.g. an
                // optional `{T,i1}` aggregate — or a float) is rejected at
                // lowering with a located type error: `checkConditionType` in
                // src/ir/lower/expr.zig gates every condition site (`if` /
                // `while` / `and` / `or`), and optionals are reduced to their
                // has_value i1 before reaching here. Folding such a
                // condition truthy is a silent miscompile (`if opt { }` always
                // takes the present branch); reaching this @panic means a
                // condition site bypassed `checkConditionType` — add the check
                // there, don't fold truthy.
                @panic("emitCondBr: non-boolean condition reached condBr — should have been rejected at lowering as a type error (see checkConditionType in src/ir/lower/expr.zig)");
            }
        }
        _ = c.LLVMBuildCondBr(self.e.builder, cond, then_bb, else_bb);
        self.e.advanceRefCounter();
    }

    // ── Box/Unbox Any ──────────────────────────────────────
    // `any` = { data: i64 @0, typeId: i64 @8 } where the data word is the
    // ADDRESS of the value (a borrow — Odin's Raw_Any {data, id}, same
    // order). The {ptr, typeId} prefix is SHARED with protocol values.
    // Lowering guarantees box_any's operand is a pointer (borrowed lvalue
    // storage or a spilled frame temp) pointing at exactly
    // @sizeOf(typeId) bytes.
    pub fn emitBoxAny(self: Ops, ba: BoxAny) void {
        const addr = self.e.resolveRef(ba.operand);
        if (c.LLVMGetTypeKind(c.LLVMTypeOf(addr)) != c.LLVMPointerTypeKind) {
            // Backend tripwire: a non-address operand means a lowering site
            // bypassed `boxAnyOf` — fix the site, don't coerce here.
            @panic("emitBoxAny: operand is not an address — box_any takes the value's ADDRESS (route the site through Lowering.boxAnyOf)");
        }
        const any_ty = self.e.getAnyStructType();
        const tag = c.LLVMConstInt(self.e.cached_i64, ba.source_type.index(), 0);
        const data = c.LLVMBuildPtrToInt(self.e.builder, addr, self.e.cached_i64, "ba.data");
        var result = c.LLVMGetUndef(any_ty);
        result = c.LLVMBuildInsertValue(self.e.builder, result, data, 0, "ba.val");
        result = c.LLVMBuildInsertValue(self.e.builder, result, tag, 1, "ba.tag");
        self.e.mapRef(result);
    }

    pub fn emitUnboxAny(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const any_val = self.e.resolveRef(un.operand);
        const any_kind = c.LLVMGetTypeKind(c.LLVMTypeOf(any_val));
        if (any_kind == c.LLVMStructTypeKind and instruction.ty != .void) {
            // Typed LOAD through the view's data pointer (word 0).
            const raw = c.LLVMBuildExtractValue(self.e.builder, any_val, 0, "ua.raw");
            const ptr = c.LLVMBuildIntToPtr(self.e.builder, raw, self.e.cached_ptr, "ua.ptr");
            self.e.mapRef(self.buildLoad(instruction.ty, ptr, "ua.load", false));
        } else {
            self.e.mapRef(self.e.undefOf(instruction.ty));
        }
    }

    /// The view's data pointer itself (no load). Result type follows the
    /// instruction (an i64 address word or any pointer type).
    pub fn emitAnyData(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const any_val = self.e.resolveRef(un.operand);
        const raw = c.LLVMBuildExtractValue(self.e.builder, any_val, 0, "ad.raw");
        const target_ty = self.e.toLLVMType(instruction.ty);
        if (c.LLVMGetTypeKind(target_ty) == c.LLVMPointerTypeKind) {
            self.e.mapRef(c.LLVMBuildIntToPtr(self.e.builder, raw, target_ty, "ad.ptr"));
        } else {
            self.e.mapRef(raw);
        }
    }

    /// Assemble an `any` view from a RUNTIME tag word and an address.
    pub fn emitMakeAny(self: Ops, ma: MakeAny) void {
        const any_ty = self.e.getAnyStructType();
        var tag = self.e.resolveRef(ma.tag);
        if (c.LLVMGetTypeKind(c.LLVMTypeOf(tag)) == c.LLVMPointerTypeKind) {
            tag = c.LLVMBuildPtrToInt(self.e.builder, tag, self.e.cached_i64, "ma.tag");
        }
        var data = self.e.resolveRef(ma.data);
        if (c.LLVMGetTypeKind(c.LLVMTypeOf(data)) == c.LLVMPointerTypeKind) {
            data = c.LLVMBuildPtrToInt(self.e.builder, data, self.e.cached_i64, "ma.data");
        }
        var result = c.LLVMGetUndef(any_ty);
        result = c.LLVMBuildInsertValue(self.e.builder, result, data, 0, "ma.d");
        result = c.LLVMBuildInsertValue(self.e.builder, result, tag, 1, "ma.t");
        self.e.mapRef(result);
    }

    // ── Reflection ops ─────────────────────────────────────
    /// The live member id an error operand carries, widened to the index a
    /// registry table is GEPed at. Out-of-range ids can't occur — ids come from
    /// the same registry the tables are built from — so no bounds branch.
    fn memberIndex(self: Ops, operand: Ref) c.LLVMValueRef {
        const raw = self.e.channelTag(self.e.resolveRef(operand), self.e.getRefIRType(operand));
        return c.LLVMBuildZExt(self.e.builder, raw, self.e.cached_i64, "member.idx");
    }

    /// The `{ptr, len}` string `global` holds at the operand's member id.
    fn emitMemberString(self: Ops, u: UnaryOp, global: c.LLVMValueRef, name: [*:0]const u8) void {
        const string_ty = self.e.getStringStructType();
        const n: u32 = @intCast(self.e.ir_mod.types.tags.names.items.len);
        const array_ty = c.LLVMArrayType(string_ty, n);
        const zero = c.LLVMConstInt(self.e.cached_i64, 0, 0);
        var indices = [2]c.LLVMValueRef{ zero, self.memberIndex(u.operand) };
        const gep = c.LLVMBuildInBoundsGEP2(self.e.builder, array_ty, global, &indices, 2, name);
        self.e.mapRef(c.LLVMBuildLoad2(self.e.builder, string_ty, gep, name));
    }

    pub fn emitErrorMemberNameGet(self: Ops, u: UnaryOp) void {
        self.emitMemberString(u, self.e.reflection().getOrBuildTagNameArray(), "emn");
    }

    pub fn emitErrorNameGet(self: Ops, u: UnaryOp) void {
        self.emitMemberString(u, self.e.reflection().getOrBuildTagQualifiedNameArray(), "eqn");
    }

    pub fn emitErrorOwnerGet(self: Ops, u: UnaryOp) void {
        const global = self.e.reflection().getOrBuildTagOwnerTypeArray();
        const n: u32 = @intCast(self.e.ir_mod.types.tags.names.items.len);
        const array_ty = c.LLVMArrayType(self.e.cached_i64, n);
        const zero = c.LLVMConstInt(self.e.cached_i64, 0, 0);
        var indices = [2]c.LLVMValueRef{ zero, self.memberIndex(u.operand) };
        const gep = c.LLVMBuildInBoundsGEP2(self.e.builder, array_ty, global, &indices, 2, "eow.gep");
        self.e.mapRef(c.LLVMBuildLoad2(self.e.builder, self.e.cached_i64, gep, "eow.load"));
    }

    /// The live member's payload behind an `any` view. A channel is its member
    /// word plus the payload area it reserves, so a channel whose members are
    /// all void has no area and views as `void`.
    fn emitAnyErrorPayloadView(self: Ops, u: UnaryOp) void {
        const av = self.e.resolveRef(u.operand);
        const data = c.LLVMBuildExtractValue(self.e.builder, av, 0, "aepv.data");
        const tid = c.LLVMBuildExtractValue(self.e.builder, av, 1, "aepv.tid");
        const zero = c.LLVMConstInt(self.e.cached_i64, 0, 0);
        const word = c.LLVMConstInt(self.e.cached_i64, 4, 0);

        const ptr = c.LLVMBuildIntToPtr(self.e.builder, data, self.e.cached_ptr, "aepv.ptr");
        const raw = c.LLVMBuildLoad2(self.e.builder, self.e.cached_i32, ptr, "aepv.word");
        const member = c.LLVMBuildZExt(self.e.builder, raw, self.e.cached_i64, "aepv.member");

        const sizes = self.e.reflection().getOrBuildScalarTable(.size);
        const size_arr = c.LLVMArrayType(self.e.cached_i64, self.e.type_size_array_len);
        var size_idx = [2]c.LLVMValueRef{ zero, tid };
        const size_gep = c.LLVMBuildInBoundsGEP2(self.e.builder, size_arr, sizes, &size_idx, 2, "aepv.sgep");
        const size = c.LLVMBuildLoad2(self.e.builder, self.e.cached_i64, size_gep, "aepv.size");
        const has_area = c.LLVMBuildICmp(self.e.builder, c.LLVMIntUGT, size, word, "aepv.area");

        const ptypes = self.e.reflection().getOrBuildTagPayloadTypeArray();
        const ptype_arr = c.LLVMArrayType(self.e.cached_i64, @intCast(self.e.ir_mod.types.tags.payloads.items.len));
        var ptype_idx = [2]c.LLVMValueRef{ zero, member };
        const ptype_gep = c.LLVMBuildInBoundsGEP2(self.e.builder, ptype_arr, ptypes, &ptype_idx, 2, "aepv.pgep");
        const declared = c.LLVMBuildLoad2(self.e.builder, self.e.cached_i64, ptype_gep, "aepv.ptype");

        const void_tid = c.LLVMConstInt(self.e.cached_i64, TypeId.void.index(), 0);
        const type_id = c.LLVMBuildSelect(self.e.builder, has_area, declared, void_tid, "aepv.t");
        const area = c.LLVMBuildSelect(self.e.builder, has_area, c.LLVMBuildAdd(self.e.builder, data, word, "aepv.area.addr"), zero, "aepv.d");

        var result = c.LLVMGetUndef(self.e.getAnyStructType());
        result = c.LLVMBuildInsertValue(self.e.builder, result, area, 0, "aepv.ins.d");
        result = c.LLVMBuildInsertValue(self.e.builder, result, type_id, 1, "aepv.ins.t");
        self.e.mapRef(result);
    }

    pub fn emitErrorPayloadView(self: Ops, u: UnaryOp) void {
        if (self.e.getRefIRType(u.operand) == TypeId.any) return self.emitAnyErrorPayloadView(u);
        // The live member's payload as an `any`: its TypeId out of the
        // member-payload-type table at the runtime member id, over the address
        // of the channel's payload area. A payload-free channel reserves no
        // area, so the view is `void` over a null address.
        const chan = self.e.getRefIRType(u.operand);
        const val = self.e.resolveRef(u.operand);
        const no_area = if (chan) |ch| !self.e.ir_mod.types.isPayloadCarryingChannel(ch) else true;
        const type_id = if (no_area)
            c.LLVMConstInt(self.e.cached_i64, TypeId.void.index(), 0)
        else blk: {
            const tag = self.e.channelTag(val, chan);
            const idx = c.LLVMBuildZExt(self.e.builder, tag, self.e.cached_i64, "epv.idx");
            const global = self.e.reflection().getOrBuildTagPayloadTypeArray();
            const n: u32 = @intCast(self.e.ir_mod.types.tags.payloads.items.len);
            const array_ty = c.LLVMArrayType(self.e.cached_i64, n);
            const zero = c.LLVMConstInt(self.e.cached_i64, 0, 0);
            var indices = [2]c.LLVMValueRef{ zero, idx };
            const gep = c.LLVMBuildInBoundsGEP2(self.e.builder, array_ty, global, &indices, 2, "epv.gep");
            break :blk c.LLVMBuildLoad2(self.e.builder, self.e.cached_i64, gep, "epv.type");
        };
        const data = if (!no_area)
            c.LLVMBuildPtrToInt(self.e.builder, self.e.channelPayloadAddr(chan.?, val), self.e.cached_i64, "epv.data")
        else
            c.LLVMConstInt(self.e.cached_i64, 0, 0);
        var result = c.LLVMGetUndef(self.e.getAnyStructType());
        result = c.LLVMBuildInsertValue(self.e.builder, result, data, 0, "epv.d");
        result = c.LLVMBuildInsertValue(self.e.builder, result, type_id, 1, "epv.t");
        self.e.mapRef(result);
    }

    // ── Switch branch ──────────────────────────────────────
    pub fn emitSwitchBr(self: Ops, sw: SwitchBranch, func_idx: u32) void {
        const raw_operand = self.e.channelTag(self.e.resolveRef(sw.operand), self.e.getRefIRType(sw.operand));
        const operand = if (self.e.getRefIRType(sw.operand) == .type_value) self.scalarTableRead(.canonical_type, raw_operand) else raw_operand;
        const default_bb = self.e.getBlock(func_idx, sw.default);
        const switch_inst = c.LLVMBuildSwitch(self.e.builder, operand, default_bb, @intCast(sw.cases.len));
        for (sw.cases) |case| {
            const case_val = c.LLVMConstInt(c.LLVMTypeOf(operand), @bitCast(case.value), 0);
            const case_bb = self.e.getBlock(func_idx, case.target);
            c.LLVMAddCase(switch_inst, case_val, case_bb);
        }
        self.e.advanceRefCounter();
        if (sw.category_cases.len > 0) {
            var claimed = std.AutoHashMap(i64, void).init(self.e.alloc);
            defer claimed.deinit();
            for (sw.cases) |case| claimed.put(case.value, {}) catch unreachable;
            for (0..self.e.ir_mod.types.infos.items.len) |idx| {
                if (claimed.contains(@intCast(idx))) continue;
                const tid = TypeId.fromIndex(@intCast(idx));
                for (sw.category_cases) |case| {
                    if (!self.e.ir_mod.types.inCategory(tid, case.category)) continue;
                    c.LLVMAddCase(switch_inst, c.LLVMConstInt(c.LLVMTypeOf(operand), idx, 0), self.e.getBlock(func_idx, case.target));
                    break;
                }
            }
        }
    }

    // ── Closure creation ───────────────────────────────────
    pub fn emitClosureCreate(self: Ops, cc: ClosureCreate) void {
        const fn_val = self.e.func_map.get(cc.func.index()) orelse c.LLVMGetUndef(self.e.cached_ptr);
        const env_val = if (cc.env.isNone()) c.LLVMConstNull(self.e.cached_ptr) else self.e.resolveRef(cc.env);
        const closure_ty = self.e.getClosureStructType();
        var result = c.LLVMGetUndef(closure_ty);
        result = c.LLVMBuildInsertValue(self.e.builder, result, fn_val, 0, "cc.fn");
        result = c.LLVMBuildInsertValue(self.e.builder, result, env_val, 1, "cc.env");
        self.e.mapRef(result);
    }

    // ── Vector ops ─────────────────────────────────────────
    pub fn emitVecSplat(self: Ops, instruction: *const Inst, un: UnaryOp) void {
        const vec_ty = self.e.toLLVMType(instruction.ty);
        const scalar = self.e.coerceArg(self.e.resolveRef(un.operand), c.LLVMGetElementType(vec_ty));
        const vec_len = c.LLVMGetVectorSize(vec_ty);
        const undef = c.LLVMGetUndef(vec_ty);
        const first = c.LLVMBuildInsertElement(self.e.builder, undef, scalar, c.LLVMConstInt(self.e.cached_i32, 0, 0), "splat.ins");
        const mask = c.LLVMConstNull(c.LLVMVectorType(self.e.cached_i32, vec_len));
        self.e.mapRef(c.LLVMBuildShuffleVector(self.e.builder, first, undef, mask, "splat"));
    }

    pub fn emitVecExtract(self: Ops, instruction: *const Inst, bin: BinOp) void {
        const vec = self.e.resolveRef(bin.lhs);
        const idx = self.e.resolveRef(bin.rhs);
        const lane = c.LLVMBuildExtractElement(self.e.builder, vec, idx, "vext");
        self.e.mapRef(self.e.coerceArg(lane, self.e.toLLVMType(instruction.ty)));
    }

    pub fn emitVecInsert(self: Ops, tri: TriOp) void {
        const vec = self.e.resolveRef(tri.a);
        const idx = self.e.resolveRef(tri.b);
        const val = self.e.coerceArg(self.e.resolveRef(tri.c), c.LLVMGetElementType(c.LLVMTypeOf(vec)));
        self.e.mapRef(c.LLVMBuildInsertElement(self.e.builder, vec, val, idx, "vins"));
    }

    // ── Block params ───────────────────────────────────────
    pub fn emitBlockParam(self: Ops, instruction: *const Inst, bp: BlockParam) void {
        if (self.e.isMemoryResident(instruction.ty)) {
            return self.e.mapRef(self.e.blockParamSlot(bp.block, bp.param_index, instruction.ty));
        }
        // Create a PHI node — incoming values are filled in by fixupPhiNodes
        const ty = self.e.toLLVMType(instruction.ty);
        const phi = c.LLVMBuildPhi(self.e.builder, ty, "bp");
        self.e.pending_phis.append(self.e.alloc, .{
            .phi = phi,
            .block_id = bp.block,
            .param_index = bp.param_index,
        }) catch unreachable;
        self.e.mapRef(phi);
    }
};

/// The LLVM params a function type of `params` takes: a `void` param has none.
fn passedParamCount(params: []const TypeId) usize {
    var n: usize = 0;
    for (params) |p| {
        if (p != .void) n += 1;
    }
    return n;
}
