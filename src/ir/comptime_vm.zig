//! The comptime machine: a byte-addressable, SUSPENDABLE evaluator.
//!
//! Comptime values are NATIVE BYTES (like runtime), not a tagged `Value` union.
//! This module is both the machine substrate — byte-addressable memory backed by
//! an ARENA of stable host allocations (each `allocBytes` never moves; freed
//! wholesale on `deinit`), plus a per-call `Frame` holding a register file — and
//! the executor that walks the SSA IR over it. `Addr` is the allocation's real
//! host pointer, so a comptime pointer and an FFI-returned host pointer are the
//! same kind of value.
//!
//! One evaluation is ONE native-async task (`comptime_async`): `evaluate` starts
//! the interpreter with `std.Io.async` and collects it with `Future.await`. The
//! interpreter itself stays plainly recursive — `run` walks blocks, `invoke`
//! calls `run` — so a call chain IS the task's Zig stack, and `Vm.awaitFact`
//! parks that whole chain without reifying a frame. The driver loop between
//! `async` and `await` is the seam the VM's own bookmark scheduler plugs into:
//! it answers the pending fact and resumes the same continuation at the
//! awaiting instruction. A scheduler that cannot answer yet hands the whole
//! `Evaluation` back PARKED — VM, task, heap, and VM-local Context intact —
//! and its owner resumes it when the fact fires. With no scheduler every await
//! answers `.unavailable` and the evaluation refuses through its ordinary
//! staged path.
//!
//! Value model: a register (`Reg`) is a raw 64-bit word that is EITHER an
//! immediate scalar (its bits) OR an `Addr` into comptime memory (for
//! aggregates) — interpreted by the IR result type, exactly like a real machine
//! / LLVM. Scalars up to 64 bits (sx's widest is `i64`/`u64`/`f64`) fit a
//! register directly; structs/arrays/slices live in comptime memory and a
//! register holds their address.
//!
//! Target-awareness lives in the EXECUTOR, not here: this module only moves raw
//! bytes. Ordinary target layout is supplied by the type table. During VM
//! execution, pointer-bearing temporary aggregates use host pointer width because
//! their words are real host addresses; the target width is restored before IR
//! emission, so cross-compilation retains its target ABI.
//!
//! `Machine` (arena-backed memory + scalar word read/write + byte views) holds the
//! comptime stack + heap; `Frame` is the per-call register file. No memory is
//! freed before `deinit`: a returning frame copies an aggregate result out to its
//! caller and hands its copy slots to later frames.

const std = @import("std");
const inst_mod = @import("inst.zig");
const comptime_async = @import("comptime_async.zig");
const types = @import("types.zig");
const intrinsics = @import("intrinsics.zig");
const mod_mod = @import("module.zig");
const verify = @import("verify.zig");
const comptime_value = @import("comptime_value.zig");
const compiler_hooks = @import("compiler_hooks.zig");
const host_ffi = @import("host_ffi.zig");
const comptime_fs = @import("comptime_fs.zig");
const errors_mod = @import("../errors.zig");
const Value = comptime_value.Value;
const Inst = inst_mod.Inst;
const Ref = inst_mod.Ref;
const BlockId = inst_mod.BlockId;
const Function = inst_mod.Function;
const Module = mod_mod.Module;
const OpTag = std.meta.Tag(inst_mod.Op);
const TypeId = types.TypeId;
const FuncId = inst_mod.FuncId;

// Error return-trace runtime (`sx_trace.c`, linked into the compiler). Each
// `Evaluation` swaps in its own `SxTraceRing` while running and restores the
// caller's ring on exit.
extern fn sx_trace_push(frame: u64) void;
extern fn sx_trace_clear() void;
extern fn sx_trace_len() u32;
extern fn sx_trace_truncated() u32;
extern fn sx_trace_frame_at(i: u32) u64;
extern fn sx_trace_swap(ring: ?*anyopaque) ?*anyopaque;

pub const sx_trace_cap: u32 = 32;

/// Layout must match `SxTraceRing` in `library/vendors/sx_trace_runtime/sx_trace.c`.
pub const SxTraceRing = extern struct {
    frames: [sx_trace_cap]u64 = @splat(0),
    count: u32 = 0,
    head: u32 = 0,
    truncated: u32 = 0,
};
const Span = inst_mod.Span;

/// A comptime memory address — a REAL host pointer (`@intFromPtr`), since the
/// machine allocates each object from an arena that never moves it. `null_addr` (0)
/// is the null sentinel (no allocation is ever at address 0), so a zeroed register
/// reads as null.
/// Because addresses are absolute host pointers, a comptime pointer and an
/// FFI-returned host pointer are the SAME kind of value: the FFI bridge hands them
/// to / from real libc with no translation.
pub const Addr = u64;
pub const null_addr: Addr = 0;

/// A raw register word: an immediate scalar's bits, or an `Addr`. The IR result
/// type tells the executor which.
pub const Reg = u64;

/// The comptime memory machine: an ARENA of host allocations serving as the
/// comptime stack + heap. Each `allocBytes` is a separate arena allocation that
/// NEVER moves and is freed wholesale on `deinit` (no per-object free — comptime is
/// short-lived). There is NO fixed buffer and NO size cap: the arena grows through
/// its backing allocator on demand. `Addr` is the allocation's REAL host pointer,
/// so a comptime pointer and an FFI-returned host pointer are interchangeable —
/// the FFI bridge passes them to / from libc untouched.
pub const Machine = struct {
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator) Machine {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Machine) void {
        self.arena.deinit();
    }

    /// Allocate `size` ZEROED bytes aligned to `alignment`; returns the address (a
    /// stable host pointer). `size == 0` still yields a valid, non-null address.
    /// Over-allocates to honor a RUNTIME alignment (`Allocator.alignedAlloc` needs a
    /// comptime alignment) and aligns the base up within the block.
    pub fn allocBytes(self: *Machine, size: usize, alignment: usize) Addr {
        const a = if (alignment == 0) 1 else alignment;
        const n = @max(size, 1);
        const raw = self.arena.allocator().alloc(u8, n + a - 1) catch @panic("comptime VM: out of memory");
        @memset(raw, 0);
        const aligned = std.mem.alignForward(usize, @intFromPtr(raw.ptr), a);
        return @intCast(aligned);
    }

    /// Read a `size`-byte (1/2/4/8) little-endian scalar at `addr` into a register
    /// word (zero-extended). A null / oversized access returns `error.OutOfBounds`
    /// (NOT a panic) so a malformed comptime run bails rather than crashing.
    /// (Addresses are absolute host pointers, so there is no
    /// upper-bound check — a non-null wild address would fault; the `Frame` `bad_ref`
    /// guard catches the dominant malformed-IR vector before any such deref.)
    pub fn readWord(_: *const Machine, addr: Addr, size: usize) error{OutOfBounds}!Reg {
        if (addr == null_addr or size > 8) return error.OutOfBounds;
        const p: [*]const u8 = @ptrFromInt(@as(usize, @intCast(addr)));
        var buf: [8]u8 = @splat(0);
        @memcpy(buf[0..size], p[0..size]);
        return std.mem.readInt(u64, &buf, .little);
    }

    /// Write the low `size` bytes (1/2/4/8) of register word `val` little-endian at
    /// `addr`. Null-checked → `error.OutOfBounds` (not a panic).
    pub fn writeWord(_: *Machine, addr: Addr, size: usize, val: Reg) error{OutOfBounds}!void {
        if (addr == null_addr or size > 8) return error.OutOfBounds;
        const p: [*]u8 = @ptrFromInt(@as(usize, @intCast(addr)));
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, val, .little);
        @memcpy(p[0..size], buf[0..size]);
    }

    /// A mutable byte view of `len` bytes at `addr` (for aggregate copies / slice
    /// payloads). Null-checked → `error.OutOfBounds`. A zero-length view is always
    /// valid. The view stays valid across later `allocBytes` — the arena never moves
    /// an allocation.
    pub fn bytes(_: *Machine, addr: Addr, len: usize) error{OutOfBounds}![]u8 {
        if (len == 0) return &[_]u8{};
        if (addr == null_addr) return error.OutOfBounds;
        const p: [*]u8 = @ptrFromInt(@as(usize, @intCast(addr)));
        return p[0..len];
    }
};

/// One call frame: a register file indexed by IR `Ref` index. The register file IS
/// per-call (each `run` gets a fresh one sized to its callee's Ref space).
pub const Frame = struct {
    regs: []Reg,
    gpa: std.mem.Allocator,
    /// Set when `get`/`set` is handed an out-of-range Ref index — a malformed IR
    /// (e.g. a `ret Ref.none` left by an unresolved name during LOWERING-time
    /// comptime eval). The `run` loop checks it after each instruction and bails,
    /// so the VM never panics on imperfect IR.
    bad_ref: bool = false,

    pub fn init(gpa: std.mem.Allocator, num_regs: usize) Frame {
        const regs = gpa.alloc(Reg, num_regs) catch @panic("comptime VM: out of memory (frame regs)");
        @memset(regs, 0);
        return .{ .regs = regs, .gpa = gpa };
    }

    pub fn deinit(self: *Frame) void {
        self.gpa.free(self.regs);
    }

    pub fn get(self: *Frame, ref_index: usize) Reg {
        if (ref_index >= self.regs.len) {
            self.bad_ref = true;
            return 0;
        }
        return self.regs[ref_index];
    }

    pub fn set(self: *Frame, ref_index: usize, word: Reg) void {
        if (ref_index >= self.regs.len) {
            self.bad_ref = true;
            return;
        }
        self.regs[ref_index] = word;
    }
};

/// Why the most recent `tryEval` returned `null` (a bail) — the bail `detail`
/// (op name / one-line reason), or a fixed string for the structural skips. The
/// host reads it under a coverage-trace gate to learn what to port next. Cleared at
/// the top of every `tryEval`; meaningful only when `tryEval` returned `null`.
pub var last_bail_reason: ?[]const u8 = null;
var missing_op_buf: [128]u8 = undefined;

/// True iff the most recent `tryEval` bail happened at the RESULT-BRIDGE step
/// (`regToValue` — the comptime function RAN to completion but its result shape
/// cannot be materialized into a host `Value`), as opposed to an EXECUTION bail
/// (`runEntry` couldn't evaluate the body — an unported op, a VM
/// `DivisionByZero`, etc.). Both kinds fail the build: `@run` evaluates at
/// compile time or the compile fails. Meaningful only when `tryEval` returned
/// `null`; cleared at the top of every `tryEval`.
pub var last_bail_was_bridge: bool = false;

// ── Fact-await seam ─────────────────────────────────────────────────────────
//
// A comptime evaluation can reach a question whose answer is not yet FINAL. The
// one such question is "what is this open set's layout", since a member declared
// later still grows the set.
// Instead of failing on the spot, the evaluation awaits that fact: it parks, the driver
// asks the evaluation's own scheduler, and the same continuation resumes with
// the answer. A scheduler that cannot answer YET leaves the evaluation parked
// and its owner — the expansion worklist — resumes it once the fact fires.
// With no scheduler every await answers `.unavailable` on the spot and the
// evaluation refuses through its ordinary staged path.

/// The fact a parked evaluation is waiting on: an open set's layout, read
/// before the program's sets froze — a member declared later would change the
/// answer.
pub const FactRequest = struct {
    /// The type whose measurement waits.
    measured: TypeId,
};

/// The answer to an awaited fact. `.published` means it is now recorded in the
/// module and the evaluation should re-read it; `.unavailable` means it never
/// will be, and the evaluation fails through its ordinary path.
pub const FactResolution = enum { published, unavailable };

/// What a scheduler does with the fact a parked evaluation awaits: answer it
/// now, or leave the evaluation parked for its owner to resume once the fact
/// fires.
pub const FactAnswer = union(enum) {
    now: FactResolution,
    later,
};

/// Resolves the fact a parked evaluation awaits, running whatever work that
/// needs while the evaluation is suspended, and answers which type names the
/// program declares. Carried by the `Vm` that installed it, so two evaluations
/// under different owners never share one.
pub const FactScheduler = struct {
    ctx: ?*anyopaque,
    resolve: *const fn (ctx: ?*anyopaque, request: FactRequest) FactAnswer,
    /// True when the program's source declares a named type `name`, whether or
    /// not that declaration has registered its slot yet.
    declares_type: *const fn (ctx: ?*anyopaque, name: types.StringId) bool,
};

/// One OWNED comptime evaluation: the VM — its heap, globals, and VM-local
/// Context — plus the native-async task every nested `run`/`invoke` frame lives
/// on. `start` runs it to its result or to its first unanswered fact; a PARKED
/// evaluation keeps all of that intact past the call that began it, so its owner
/// can let other work proceed and resume the very same continuation later.
pub const Evaluation = struct {
    gpa: std.mem.Allocator,
    module: *const Module,
    func_id: FuncId,
    /// The module's real (target) pointer width. VM aggregates hold host
    /// pointers, so the table is switched to host width for the duration of a
    /// RUN and switched back whenever control leaves the evaluation — a parked
    /// evaluation hands the compiler its target ABI back until it resumes.
    target_pointer_size: u8,
    vm: Vm,
    /// Dedicated return-trace ring active while this evaluation runs.
    trace_ring: SxTraceRing = .{},
    /// Active ring saved across park/resume cycles (`&e.trace_ring` initially).
    active_trace_ring: ?*anyopaque = null,
    /// Storage for the explicit callback argument (the `@BuildOptions` address).
    extra_arg: [1]Reg = .{null_addr},
    future: std.Io.Future(Error!Reg),
    state: State,

    pub const State = union(enum) {
        /// Ran to its result, or bailed (`null`; `last_bail_reason` names why).
        completed: ?Value,
        /// Suspended at the awaiting instruction, on this fact.
        parked: FactRequest,
    };

    /// The value this evaluation produced. Only an owner that installed a
    /// scheduler can be handed a parked evaluation; every other caller reads
    /// its result here.
    pub fn completed(e: *const Evaluation) ?Value {
        return switch (e.state) {
            .completed => |v| v,
            .parked => unreachable,
        };
    }

    /// Whether a bail reached a recovery value.
    pub fn reachedRecovery(e: *const Evaluation) bool {
        return e.vm.reached_recovery;
    }

    fn activeTraceRing(self: *const Evaluation) *const SxTraceRing {
        if (self.active_trace_ring) |ring| return @ptrCast(@alignCast(ring));
        return &self.trace_ring;
    }

    pub fn traceLen(e: *const Evaluation) u32 {
        return @min(e.activeTraceRing().count, sx_trace_cap);
    }

    pub fn traceTruncated(e: *const Evaluation) bool {
        return e.activeTraceRing().truncated != 0;
    }

    /// Frame `idx` in oldest-to-newest order over surviving frames, or null when out of range.
    pub fn traceFrameAt(e: *const Evaluation, idx: u32) ?u64 {
        const ring = e.activeTraceRing();
        const count = @min(ring.count, sx_trace_cap);
        if (idx >= count) return null;
        const base: u32 = if (count == sx_trace_cap) ring.head % sx_trace_cap else 0;
        return ring.frames[(base + idx) % sx_trace_cap];
    }

    /// Hand the awaited fact's answer to the parked evaluation and run it on.
    /// The resume lands AT the awaiting instruction, with every frame below it
    /// the one that parked — nothing before it runs a second time.
    pub fn resumeWith(e: *Evaluation, resolution: FactResolution) void {
        @constCast(&e.module.types).pointer_size = @sizeOf(usize);
        e.deliver(resolution);
        e.pump();
    }

    /// Release the evaluation and everything it owns. A still-parked one is
    /// abandoned: its task never resumes, so its stack goes back to the pool
    /// along with the heap it referenced.
    pub fn destroy(e: *Evaluation) void {
        if (e.state == .parked) comptime_async.abandon(e.vm.parked_task.?);
        e.vm.deinit();
        e.gpa.destroy(e);
    }

    fn launch(e: *Evaluation, extra: []const Reg) void {
        e.vm.own_trace_ring = &e.trace_ring;
        e.active_trace_ring = &e.trace_ring;
        {
            const prev_trace = sx_trace_swap(e.active_trace_ring);
            defer e.active_trace_ring = sx_trace_swap(prev_trace);
            e.future = comptime_async.io().async(evaluationTask, .{ &e.vm, e.func_id, extra });
        }
        e.pump();
    }

    fn deliver(e: *Evaluation, resolution: FactResolution) void {
        const prev_trace = sx_trace_swap(e.active_trace_ring);
        defer e.active_trace_ring = sx_trace_swap(prev_trace);
        e.vm.deliverFact(resolution);
    }

    /// Run until the task finishes or its scheduler leaves a fact unanswered.
    /// Every nested frame lives on the task's stack, so a park suspends the
    /// complete chain and each loop turn resumes the same continuation.
    fn pump(e: *Evaluation) void {
        while (e.vm.pending_fact) |request| {
            const scheduler = e.vm.fact_scheduler.?;
            switch (scheduler.resolve(scheduler.ctx, request)) {
                .now => |resolution| e.deliver(resolution),
                .later => {
                    e.restoreTargetWidth();
                    e.state = .{ .parked = request };
                    return;
                },
            }
        }
        e.finish();
    }

    fn finish(e: *Evaluation) void {
        const reg = e.future.await(comptime_async.io()) catch |err| {
            last_bail_reason = e.vm.detail orelse @errorName(err);
            e.restoreTargetWidth();
            e.state = .{ .completed = null };
            return;
        };
        const func = e.module.getFunction(e.func_id);
        // A void/noreturn entry (a `@run <expr>;` side-effect) produces no value —
        // `regToValue` would bail on the void type, so yield `.void_val` directly.
        const value: ?Value = if (func.ret == .void or func.ret == .noreturn)
            .void_val
        else
            e.vm.regToValue(e.gpa, &e.module.types, reg, func.ret) catch |err| blk: {
                // The body RAN; only the result bridge failed.
                last_bail_was_bridge = true;
                last_bail_reason = e.vm.detail orelse @errorName(err);
                break :blk null;
            };
        // The evaluation's `@BuildOptions` instance becomes the build config's
        // snapshot; a copy-out failure fails the evaluation like a bridge failure.
        var result = value;
        snapshot: {
            const addr = e.vm.build_options_addr orelse break :snapshot;
            const bc = e.vm.build_config orelse break :snapshot;
            if (e.vm.snapshotValue(e.gpa, &e.module.types, addr, bc.options_ty)) |snap| {
                bc.options = e.gpa.dupe(Value, snap.aggregate) catch oom: {
                    last_bail_reason = "build options snapshot: out of memory";
                    result = null;
                    break :oom null;
                };
            } else |err| {
                last_bail_reason = e.vm.detail orelse @errorName(err);
                result = null;
            }
        }
        e.restoreTargetWidth();
        e.state = .{ .completed = result };
    }

    fn restoreTargetWidth(e: *Evaluation) void {
        @constCast(&e.module.types).pointer_size = e.target_pointer_size;
    }
};

/// Begin an owned evaluation of `func_id`; `pass_options` hands it the
/// `@BuildOptions` instance as its explicit arg. `func_id` and every function
/// it reaches are verified first, with `allowed` the recovery values they may
/// hold: a violation is an internal compiler error.
fn startEvaluation(
    gpa: std.mem.Allocator,
    module: *const Module,
    func_id: FuncId,
    build_config: ?*compiler_hooks.BuildConfig,
    source_map: ?*const std.StringHashMap([:0]const u8),
    pass_options: bool,
    scheduler: ?FactScheduler,
    allowed: verify.Allowed,
) *Evaluation {
    var found = verify.verifyReachable(module, func_id, allowed);
    defer found.deinit();
    verify.require(module, found);
    last_bail_reason = null;
    last_bail_was_bridge = false;
    const e = gpa.create(Evaluation) catch @panic("comptime VM: out of memory (evaluation)");
    e.* = .{
        .gpa = gpa,
        .module = module,
        .func_id = func_id,
        .target_pointer_size = module.types.pointer_size,
        .vm = Vm.init(gpa),
        .future = undefined,
        .state = .{ .completed = null },
    };
    e.vm.table = &module.types;
    e.vm.target_pointer_size = module.types.pointer_size;
    e.vm.module = module;
    e.vm.build_config = build_config;
    e.vm.source_map = source_map;
    e.vm.fact_scheduler = scheduler;

    const func = module.getFunction(func_id);
    if (func.is_extern or func.blocks.items.len == 0) {
        last_bail_reason = "extern / no body";
        return e;
    }
    // VM aggregates contain real host pointers, even while cross-compiling.
    // Lay those temporary values out with the host pointer width; lowering and
    // emission see the restored target width and retain the target ABI.
    @constCast(&module.types).pointer_size = @sizeOf(usize);
    const extra: []const Reg = if (pass_options) blk: {
        e.extra_arg[0] = e.vm.buildOptionsAddr() catch |err| {
            last_bail_reason = e.vm.detail orelse @errorName(err);
            e.restoreTargetWidth();
            return e;
        };
        break :blk &e.extra_arg;
    } else &.{};
    e.launch(extra);
    return e;
}

fn evaluationTask(vm: *Vm, func_id: FuncId, extra: []const Reg) Error!Reg {
    return vm.runEntryArgs(func_id, extra);
}

/// Wiring entry point: evaluate comptime function `func_id` on the comptime VM
/// and hand back the OWNED evaluation — completed with its result as a
/// `Value` (or `null` on any bail: unsupported op, no body, malformed IR), or
/// PARKED on a fact `scheduler` left unanswered. A parked evaluation belongs to
/// the caller until it resumes or destroys it; nothing parks without a
/// scheduler. The result is deep-copied into `gpa`, so it outlives the VM's
/// comptime memory.
///
/// Safe for ARBITRARY host comptime functions: the `Machine` accessors are
/// hardened to return `error.OutOfBounds` (not a debug panic) on a null/out-of-
/// range/oversized access, so a malformed run bails rather than crashing the
/// compiler. On a bail, `last_bail_reason` names the cause.
///
/// The evaluation materializes the implicit `*Context` (a comptime const-init /
/// `@run` wrapper is nullary in user args, so the implicit ctx is its sole
/// param) as a zeroed Context in its own comptime memory — VM-local, never
/// shared with another evaluation, and alive for as long as this one is.
pub fn tryEval(gpa: std.mem.Allocator, module: *const Module, func_id: inst_mod.FuncId, build_config: ?*compiler_hooks.BuildConfig, source_map: ?*const std.StringHashMap([:0]const u8), scheduler: ?FactScheduler, allowed: verify.Allowed) *Evaluation {
    return startEvaluation(gpa, module, func_id, build_config, source_map, false, scheduler, allowed);
}

/// Run a post-link build callback on the VM (the post-codegen build driver — see
/// `core.invokeByFuncId`). Like `tryEval`, but for a callback that may take the
/// `*@BuildOptions` handle as an explicit arg (the `@onBuild(cb)` form,
/// `cb: (opt: *@BuildOptions) -> bool`): when `pass_options` is set, the
/// instance is materialized from the build config's snapshot and its address
/// is passed after the implicit ctx.
pub fn runBuildCallback(gpa: std.mem.Allocator, module: *const Module, func_id: inst_mod.FuncId, build_config: ?*compiler_hooks.BuildConfig, source_map: ?*const std.StringHashMap([:0]const u8), pass_options: bool, scheduler: ?FactScheduler, allowed: verify.Allowed) *Evaluation {
    return startEvaluation(gpa, module, func_id, build_config, source_map, pass_options, scheduler, allowed);
}

/// Run a compiled `@test` thunk (`() -> i32`) on the comptime VM, capturing
/// stdout/stderr writes into `capture_output` and trapping `exit`/`abort` so a
/// panicking comptime test fails cleanly without terminating the compiler.
pub fn runTestFunc(
    gpa: std.mem.Allocator,
    module: *const Module,
    func_id: inst_mod.FuncId,
    source_map: ?*const std.StringHashMap([:0]const u8),
    capture_output: *std.ArrayList(u8),
) *Evaluation {
    last_bail_reason = null;
    last_bail_was_bridge = false;
    const e = gpa.create(Evaluation) catch @panic("comptime VM: out of memory (test evaluation)");
    e.* = .{
        .gpa = gpa,
        .module = module,
        .func_id = func_id,
        .target_pointer_size = module.types.pointer_size,
        .vm = Vm.init(gpa),
        .future = undefined,
        .state = .{ .completed = null },
    };
    e.vm.table = &module.types;
    e.vm.target_pointer_size = module.types.pointer_size;
    e.vm.module = module;
    e.vm.source_map = source_map;
    e.vm.capture_output = capture_output;

    const func = module.getFunction(func_id);
    if (func.is_extern or func.blocks.items.len == 0) {
        last_bail_reason = "extern / no body";
        return e;
    }
    @constCast(&module.types).pointer_size = @sizeOf(usize);
    e.launch(&.{});
    return e;
}

// ── Executor ────────────────────────────────────────────────────────────────
//
// Walks the SSA IR over comptime frames: each SSA result is a `Reg` word
// (immediate scalar bits, or an `Addr`). Integer math is 64-bit wrapping (`+%`,
// truncating `/` and `%` keyed on the result type's signedness, signed compares
// — a scalar `.int` is i64 regardless of the declared width). A float register
// holds f64 bits, and an `f32` result is rounded to `f32`. Alloca/load/store,
// aggregate init and projection, and calls execute over comptime memory; an op
// with no arm bails loudly (`error.Unsupported` + `detail`), never silently.

pub const Error = error{ DivisionByZero, IntegerOverflow, TypeError, Unsupported, OutOfBounds, LlvmIntrinsic };

fn isFloat(ty: TypeId) bool {
    return ty == .f32 or ty == .f64;
}

/// The register word of `value` rounded to the float type `ty`.
fn floatWord(ty: TypeId, value: f64) Reg {
    return @bitCast(if (ty == .f32) @as(f64, @as(f32, @floatCast(value))) else value);
}

fn floatArith(comptime F: type, tag: OpTag, l: F, r: F) F {
    return switch (tag) {
        .add => l + r,
        .sub => l - r,
        .mul => l * r,
        .div => l / r,
        .mod => @rem(l, r),
        else => unreachable,
    };
}

fn floatMinNum(comptime F: type, a: F, b: F) F {
    if (std.math.isNan(a)) return b;
    if (std.math.isNan(b)) return a;
    if (a == 0 and b == 0) return if (std.math.signbit(a)) a else b;
    return if (a < b) a else b;
}

fn floatMaxNum(comptime F: type, a: F, b: F) F {
    if (std.math.isNan(a)) return b;
    if (std.math.isNan(b)) return a;
    if (a == 0 and b == 0) return if (!std.math.signbit(a)) a else b;
    return if (a > b) a else b;
}

fn vectorOf(table: *const types.TypeTable, ty: TypeId) ?types.TypeInfo.VectorInfo {
    if (ty.isBuiltin()) return null;
    return switch (table.get(ty)) {
        .vector => |v| v,
        else => null,
    };
}

/// The nominal identity (`name` + stable `nominal_id`) of a `declare_type`'d slot —
/// from the forward enum placeholder OR an already-completed nominal (so a re-fill
/// preserves identity). Mirrors `compiler_lib.nominalIdent`. Null for a non-nominal
/// handle (not a `declare_type` result).
fn nominalIdentOf(info: types.TypeInfo) ?struct { name: types.StringId, nominal_id: u32 } {
    return switch (info) {
        .@"enum" => |e| .{ .name = e.name, .nominal_id = e.nominal_id },
        .@"struct" => |s| .{ .name = s.name, .nominal_id = s.nominal_id },
        else => null,
    };
}

/// A `{ name: string, ty: Type }` member decoded from comptime memory — the
/// shape of the compiler-API `Member` that `@rawRegisterType` takes.
const NamedMember = struct { name: types.StringId, ty: TypeId };

pub const Vm = struct {
    machine: Machine,
    gpa: std.mem.Allocator,
    /// Integer semantics and memory layout. Evaluation selects host pointer
    /// width while stored addresses are host pointers, then restores target width.
    table: ?*const types.TypeTable = null,
    /// The module — resolves a `call`'s callee `FuncId` to its `Function`. Optional
    /// so leaf functions (no calls) need none; a `call` bails loudly if it is absent.
    module: ?*const Module = null,
    /// The module's build config (`Module.build_config`), the one every
    /// evaluation of lowering, of emission and of the build callback shares;
    /// `@buildOptions()` materializes its instance from the config's snapshot.
    /// Null when the caller gives none, and a build primitive then bails loudly.
    build_config: ?*compiler_hooks.BuildConfig = null,
    /// This evaluation's `@BuildOptions` instance, materialized from the
    /// build config's snapshot on first use and copied back out on completion.
    build_options_addr: ?Addr = null,
    /// File → source text (the diagnostics' `import_sources`), threaded from the host
    /// so `trace_resolve` can turn a packed `(func_id, span.start)` comptime frame into
    /// `file:line:col` + the source line. Null → line/col degrade to 1 / "".
    source_map: ?*const std.StringHashMap([:0]const u8) = null,
    /// When set (comptime `@test` runs), intercepts `write(1|2, ...)` into this
    /// buffer and turns `exit`/`abort` into a clean VM failure.
    capture_output: ?*std.ArrayList(u8) = null,
    /// Owning evaluation's default return-trace ring, restored by `sx_trace_swap(null)`.
    own_trace_ring: ?*SxTraceRing = null,
    /// Current call-recursion depth, guarded against host stack overflow on deep /
    /// infinite comptime recursion.
    depth: u32 = 0,
    /// Reason for the last `error.Unsupported` / `error.TypeError` bail — the op
    /// tag name or a one-line explanation, so the host can surface a real message,
    /// not a bare error.
    detail: ?[]const u8 = null,
    /// The last bail reached a recovery value. Every body an evaluation calls
    /// reports its errors whichever pass lowers it first, so the value's site
    /// reported its error or awaits.
    reached_recovery: bool = false,
    /// The instruction a `DivisionByZero`, `IntegerOverflow` or
    /// `LlvmIntrinsic` bail failed at.
    fault_loc: ?struct { source_file: ?[]const u8, span: inst_mod.Span } = null,
    /// Per-global memo of comptime-evaluated globals: `global_get` caches a
    /// global's Reg so a chain of globals
    /// reading each other doesn't re-run inits (and so each runs at most once).
    global_cache: std.AutoHashMap(u32, Reg),
    /// Addressable storage for globals referenced through `@global`. Kept
    /// separate from value memoization so taking a scalar global's address
    /// never changes a later `global_get` into the pointer value.
    global_addr_cache: std.AutoHashMap(u32, Reg),
    /// The active call chain of `FuncId`s. `trace_frame` packs the top of this
    /// stack into a return-trace
    /// frame; pushed by `invoke`/`runEntry`, popped on return.
    call_stack: std.ArrayList(FuncId) = .empty,
    /// The fact this evaluation is parked on — read by the `evaluate` driver
    /// while the task is suspended, cleared by `deliverFact`.
    pending_fact: ?FactRequest = null,
    /// The suspended task, valid exactly while `pending_fact` is set.
    parked_task: ?*comptime_async.Task = null,
    /// The answer `deliverFact` hands back to the awaiting instruction.
    fact_resolution: FactResolution = .unavailable,
    /// This evaluation's bookmark scheduler. Null → nothing ever parks and
    /// every await answers `.unavailable` on the spot.
    fact_scheduler: ?FactScheduler = null,
    /// Every declared global this evaluation materialized, by the instance it
    /// got in comptime memory. An escaping pointer is resolved against these:
    /// an instance BASE is that global (relocate to its symbol), an address
    /// inside one is compile-time state the image never sees, unless the
    /// global's run wrapper builds it in place (`Function.builds_in_place`):
    /// the image holds the bytes that wrapper builds, so such an address is
    /// the same address inside the global.
    global_instances: std.ArrayList(GlobalInstance) = .empty,
    /// How many of `global_instances` are not `.settled`.
    open_instances: usize = 0,
    /// The globals whose initializer this evaluation is running, innermost
    /// last. Such a global has no value yet: only the run wrapper building it
    /// in place uses its instance.
    initializing: std.ArrayList(inst_mod.GlobalId) = .empty,
    /// The pointer width of the target the image is built for. The VM lays
    /// its values out at the host's (`TypeTable.pointer_size` while it runs).
    target_pointer_size: u8 = @sizeOf(usize),
    /// The image objects minted for comptime temporaries, keyed by the VM
    /// object they materialize. The map is per-evaluation, which is exactly the
    /// scope identity dedup has: two evaluations produce distinct objects.
    image_objects: std.AutoHashMap(ObjectKey, *Value.ImageObject),
    /// The slots the running frames copy aggregates into, innermost frame last.
    live_slots: std.ArrayList(Slot) = .empty,
    /// The slots of returned frames, by type, for later frames to copy into.
    spare_slots: std.AutoHashMapUnmanaged(TypeId, std.ArrayList(Addr)) = .empty,
    /// Per-evaluation POSIX thread-specific storage slots so comptime calls to
    /// `pthread_key_*` never register VM function ids with host libc.
    pthread_keys: std.AutoHashMapUnmanaged(u64, Addr) = .empty,
    next_pthread_key: u64 = 1,

    const Slot = struct { addr: Addr, ty: TypeId };

    /// A declared global's comptime instance: `size` bytes at `base`.
    pub const GlobalInstance = struct {
        base: Addr,
        size: u64,
        gid: inst_mod.GlobalId,
        state: State,

        pub const State = enum {
            /// Holds the global's value.
            settled,
            /// Handed out before the global's initializer gave it a value.
            unset,
            /// The storage the global's run wrapper builds its value in.
            building,
        };
    };

    const ObjectKey = struct { addr: Addr, ty: TypeId };

    pub const max_depth: u32 = 512;

    pub fn init(gpa: std.mem.Allocator) Vm {
        return .{
            .machine = Machine.init(gpa),
            .gpa = gpa,
            .global_cache = std.AutoHashMap(u32, Reg).init(gpa),
            .global_addr_cache = std.AutoHashMap(u32, Reg).init(gpa),
            .image_objects = std.AutoHashMap(ObjectKey, *Value.ImageObject).init(gpa),
        };
    }

    pub fn deinit(self: *Vm) void {
        self.global_cache.deinit();
        self.global_addr_cache.deinit();
        self.global_instances.deinit(self.gpa);
        self.initializing.deinit(self.gpa);
        self.image_objects.deinit();
        self.call_stack.deinit(self.gpa);
        self.live_slots.deinit(self.gpa);
        var spare = self.spare_slots.valueIterator();
        while (spare.next()) |slots| slots.deinit(self.gpa);
        self.spare_slots.deinit(self.gpa);
        self.pthread_keys.deinit(self.gpa);
        self.machine.deinit();
    }

    /// Run a comptime ENTRY function (nullary in user args): materialize the
    /// implicit `*Context` arg if the function declares one, then run. Shared by
    /// `tryEval` (the host entry) and `evalGlobal` (a comptime global's init). The
    /// materialized ctx is zeroed; a body that ignores it runs, one that uses the
    /// allocator hits unported `call_indirect` and bails.
    fn runEntry(self: *Vm, func_id: FuncId) Error!Reg {
        return self.runEntryArgs(func_id, &.{});
    }

    /// Run a comptime entry with the materialized implicit `*Context` (when the
    /// function has one) PREPENDED to `extra` explicit arg words. A nullary
    /// const-init / `@run` passes `extra = &.{}`; a post-link build callback of
    /// the `@onBuild` form passes the opaque `BuildOptions` handle.
    fn runEntryArgs(self: *Vm, func_id: FuncId, extra: []const Reg) Error!Reg {
        const module = self.module orelse return self.failMsg("comptime VM: entry run needs a module");
        const func = module.getFunction(func_id);
        if (func.initializes) |gid| self.initializing.append(self.gpa, gid) catch @panic("comptime VM: out of memory (initializing globals)");
        defer if (func.initializes) |gid| self.finishInitializer(gid);
        var argbuf: std.ArrayList(Reg) = .empty;
        defer argbuf.deinit(self.gpa);
        if (func.has_implicit_ctx) {
            argbuf.append(self.gpa, try self.materializeDefaultContext(module)) catch @panic("comptime VM: out of memory (entry args)");
        }
        for (extra) |a| argbuf.append(self.gpa, a) catch @panic("comptime VM: out of memory (entry args)");
        if (argbuf.items.len != func.params.len)
            return self.failMsg("comptime VM: entry arg count mismatch (ctx + explicit args vs params)");
        self.call_stack.append(self.gpa, func_id) catch @panic("comptime VM: out of memory (call stack)");
        defer _ = self.call_stack.pop();
        return self.run(func, argbuf.items);
    }

    /// The opaque implicit context gets its type and initializer from
    /// `kDefaultContext`. Its allocator slots dispatch through `SystemAllocator`
    /// to `@comptime.malloc`, backed by VM memory. The global must be available at
    /// this point in lowering, including scan-time type-function evaluation.
    fn materializeDefaultContext(self: *Vm, module: *const Module) Error!Addr {
        const table = self.table orelse return self.failMsg("comptime VM: default context needs a type table");
        for (module.globals.items, 0..) |*g, i| {
            if (!std.mem.eql(u8, module.types.getString(g.name), "kDefaultContext")) continue;
            const addr = self.machine.allocBytes(table.typeSizeBytes(g.ty), table.typeAlignBytes(g.ty)); // zeroed
            self.recordGlobalInstance(addr, table.typeSizeBytes(g.ty), inst_mod.GlobalId.fromIndex(@intCast(i)), .settled);
            if (g.init_val) |iv| try self.layoutConst(table, iv, g.ty, addr);
            return addr;
        }
        return self.failMsg("comptime VM: `kDefaultContext` is not emitted yet — the implicit context is unavailable in this evaluation");
    }

    /// Lay a static `ConstantValue` of type `ty` into comptime memory at `addr` (the
    /// destination is pre-zeroed). Scalars/func-refs write a word; a null/zero/undef
    /// leaf stays zeroed; an aggregate recurses per field at the type's natural
    /// offsets. Builds the default context from its global constant.
    fn layoutConst(self: *Vm, table: *const types.TypeTable, cv: inst_mod.ConstantValue, ty: TypeId, addr: Addr) Error!void {
        switch (cv) {
            // A member of a payload-carrying channel: its member word over
            // the zeroed payload area.
            .int => |v| if (table.isPayloadCarryingChannel(ty))
                try self.machine.writeWord(addr, member_bytes, @bitCast(v))
            else
                try self.writeField(table, addr, ty, @bitCast(v)),
            .boolean => |b| try self.writeField(table, addr, ty, @intFromBool(b)),
            .float => |v| try self.writeField(table, addr, ty, @bitCast(v)),
            .func_ref => |fid| try self.writeField(table, addr, ty, funcRefWord(fid)),
            .global_ref => |gid| try self.writeField(table, addr, ty, try self.evalGlobalAddress(gid)),
            .null_val => if (sliceChild(table, ty)) |child| try self.writeSliceNull(table, child, addr),
            .zeroinit, .undef => {}, // destination already zeroed
            .aggregate => |fields| {
                if (ty == .any) {
                    try self.layoutConst(table, fields[0], .u64, addr);
                    try self.layoutConst(table, fields[1], .type_value, addr + 8);
                    return;
                }
                if (ty.isBuiltin()) return self.failMsg("comptime VM: const aggregate at a builtin type");
                switch (table.get(ty)) {
                    .@"struct" => |s| for (fields, 0..) |fv, i| {
                        if (i >= s.fields.len) break;
                        try self.layoutConst(table, fv, s.fields[i].ty, addr + fieldOffset(table, ty, @intCast(i)));
                    },
                    .failable => |f| {
                        const n = table.failableValueSlotCount(f);
                        for (fields, 0..) |fv, i| {
                            const fty = if (i < n) table.failableValueSlotType(f, i) else f.err;
                            try self.layoutConst(table, fv, fty, addr + fieldOffset(table, ty, @intCast(i)));
                        }
                    },
                    .array => |a| for (fields, 0..) |fv, i| {
                        try self.layoutConst(table, fv, a.element, addr + @as(Addr, @intCast(i)) * @as(Addr, @intCast(table.typeSizeBytes(a.element))));
                    },
                    .vector => |v| for (fields, 0..) |fv, i| {
                        try self.layoutConst(table, fv, v.element, addr + @as(Addr, @intCast(i)) * @as(Addr, @intCast(table.typeSizeBytes(v.element))));
                    },
                    // A slice optional's constant is the slice's own fields.
                    .optional => |o| if (table.optionalShape(o.child) == .slice) {
                        try self.layoutConst(table, fields[0], .usize, addr);
                        try self.layoutConst(table, fields[1], table.lenTypeOf(o.child), addr + table.lenWordOf(o.child).?.offset);
                    } else {
                        if (fields.len > 0) try self.layoutConst(table, fields[0], o.child, addr);
                        if (fields.len > 1) try self.layoutConst(table, fields[1], .bool, addr + table.typeSizeBytes(o.child));
                    },
                    .slice => |sl| {
                        try self.layoutConst(table, fields[0], .usize, addr);
                        try self.layoutConst(table, fields[1], sl.len_type, addr + table.lenWordOf(ty).?.offset);
                    },
                    // `{ tag, payload area }` of a payload-free variant: the
                    // area is the zeroed destination.
                    .@"enum" => |e| try self.layoutConst(table, fields[0], e.tag_type, addr),
                    else => return self.failMsg("comptime VM: const aggregate at an unsupported type"),
                }
            },
            .string => |sid| {
                const module = self.module orelse return self.failMsg("comptime VM: const string needs a module");
                try self.writeField(table, addr, ty, try self.makeStringValue(table, module.types.getString(sid)));
            },
            // A vtable global is a struct of function pointers; each slot holds
            // the encoded func-ref an indirect comptime call dispatches through,
            // and relocates to the function's symbol on escape. A slot no call
            // dispatches holds null.
            .vtable => |fids| {
                if (ty.isBuiltin() or table.get(ty) != .@"struct") return self.failMsg("comptime VM: vtable const at a non-struct type");
                const s = table.get(ty).@"struct";
                for (fids, 0..) |slot, i| {
                    if (i >= s.fields.len) break;
                    const word: Reg = if (slot) |fid| funcRefWord(fid) else null_addr;
                    try self.writeField(table, addr + fieldOffset(table, ty, @intCast(i)), s.fields[i].ty, word);
                }
            },
        }
    }

    /// Evaluate comptime global `gid` to its Reg value — lazily running its
    /// `comptime_func` (with implicit-ctx bootstrap), or reading a scalar static
    /// `init_val` — memoized in `global_cache`. A global with a settled
    /// instance is that instance's value; an instance handed out before the
    /// initializer ran takes the value it gives.
    fn evalGlobal(self: *Vm, gid: inst_mod.GlobalId) Error!Reg {
        const module = self.module orelse return self.failMsg("comptime VM: global_get needs a module");
        const idx = gid.index();
        if (idx >= module.globals.items.len) return self.failMsg("comptime VM: global_get index out of range");
        const global = &module.globals.items[idx];
        const table = try self.requireTable();
        const aggregate = kindOf(table, global.ty) == .aggregate;
        if (self.instanceOf(gid)) |gi| {
            if (gi.state == .settled or (gi.state == .building and self.isBuilding(gid)))
                return if (aggregate) gi.base else self.readField(table, gi.base, global.ty);
        }
        if (self.isInitializing(gid)) return self.failUnfinished(gid, .read);
        if (self.global_cache.get(idx)) |r| return r;
        const r: Reg = if (global.comptime_func) |fid|
            try self.runSuccess(module, module.getFunction(fid).ret, global.name, try self.runEntry(fid))
        else if (global.init_val) |iv|
            try self.constToReg(iv, global.ty)
        else
            return self.failMsg("comptime VM: global_get of a global with no comptime_func / init_val");
        const instance = self.instanceOf(gid) orelse {
            self.global_cache.put(idx, r) catch @panic("comptime VM: out of memory (global cache)");
            return r;
        };
        if (aggregate) _ = try self.copyAggregate(table, r, global.ty, instance.base) else try self.writeField(table, instance.base, global.ty, r);
        self.settle(instance);
        return if (aggregate) instance.base else r;
    }

    /// Leave global `gid`'s initializer: the instance it built in place, if
    /// any, holds its value.
    fn finishInitializer(self: *Vm, gid: inst_mod.GlobalId) void {
        _ = self.initializing.pop();
        if (self.instanceOf(gid)) |gi| if (gi.state == .building) self.settle(gi);
    }

    fn isInitializing(self: *const Vm, gid: inst_mod.GlobalId) bool {
        for (self.initializing.items) |g| if (g == gid) return true;
        return false;
    }

    /// Whether the innermost initializer running is global `gid`'s run
    /// wrapper building it in place.
    fn isBuilding(self: *const Vm, gid: inst_mod.GlobalId) bool {
        const innermost = self.initializing.getLastOrNull() orelse return false;
        if (innermost != gid) return false;
        return buildsInPlace(self.module.?, gid);
    }

    fn buildsInPlace(module: *const Module, gid: inst_mod.GlobalId) bool {
        const fid = module.globals.items[gid.index()].comptime_func orelse return false;
        return module.getFunction(fid).builds_in_place;
    }

    const Access = enum { read, write };

    /// The innermost initializer running uses global `gid`, whose own
    /// initializer is still running: a cycle.
    fn failUnfinished(self: *Vm, gid: inst_mod.GlobalId, access: Access) error{Unsupported} {
        const module = self.module.?;
        const user = module.types.getString(module.globals.items[self.initializing.getLast().index()].name);
        const used = module.types.getString(module.globals.items[gid.index()].name);
        return switch (access) {
            .read => self.failFmt("the initializer of '{s}' reads the value of '{s}', whose own initializer is still running", .{ user, used }),
            .write => self.failFmt("the initializer of '{s}' writes to '{s}', whose own initializer is still running", .{ user, used }),
        };
    }

    /// Before `len` bytes at `addr` are read or written: an unset instance
    /// they reach takes its global's value. An instance whose global's
    /// initializer is still running is used only by the run wrapper building
    /// it in place.
    fn touch(self: *Vm, addr: Addr, len: usize, access: Access) Error!void {
        if (self.open_instances == 0) return;
        var i: usize = 0;
        while (i < self.global_instances.items.len) : (i += 1) {
            const gi = self.global_instances.items[i];
            if (gi.state == .settled) continue;
            if (addr + @max(len, 1) <= gi.base or addr >= gi.base + @max(gi.size, 1)) continue;
            if (self.isInitializing(gi.gid)) {
                if (gi.state == .building and self.isBuilding(gi.gid)) continue;
                return self.failUnfinished(gi.gid, access);
            }
            _ = try self.evalGlobal(gi.gid);
        }
    }

    /// Convert a static `ConstantValue` (a global's `init_val`) to a Reg. An
    /// aggregate-kinded type is laid out in comptime memory and the Reg is its
    /// address; a scalar converts to the value word (float regs hold f64 bits —
    /// storage narrows f32). Any other constant kind bails loudly.
    fn constToReg(self: *Vm, cv: inst_mod.ConstantValue, ty: TypeId) Error!Reg {
        const table = try self.requireTable();
        if (kindOf(table, ty) == .aggregate) {
            const addr = self.machine.allocBytes(table.typeSizeBytes(ty), table.typeAlignBytes(ty));
            try self.layoutConst(table, cv, ty, addr);
            return addr;
        }
        return switch (cv) {
            .int => |v| normalizeWord(table, ty, @bitCast(v)),
            .boolean => |b| @intFromBool(b),
            .float => |v| @bitCast(v),
            .null_val, .zeroinit, .undef => null_addr,
            .func_ref => |fid| funcRefWord(fid),
            else => self.failMsg("comptime VM: global_get static init kind not yet supported (string/aggregate/vtable)"),
        };
    }

    /// The address of global `gid`'s instance in this evaluation, laid out
    /// once. Taking it runs no initializer: a global whose value an
    /// initializer gives gets an unset instance, which takes the value on its
    /// first use (`touch`). The run wrapper building the global in place
    /// builds in its instance.
    fn evalGlobalAddress(self: *Vm, gid: inst_mod.GlobalId) Error!Reg {
        const module = self.module orelse return self.failMsg("comptime VM: global address needs a module");
        const idx = gid.index();
        if (idx >= module.globals.items.len) return self.failMsg("comptime VM: global address out of range");
        const g = &module.globals.items[idx];
        const table = try self.requireTable();
        const builds = self.isBuilding(gid);
        if (self.instanceOf(gid)) |gi| {
            if (builds and gi.state == .unset) gi.state = .building;
            return gi.base;
        }
        const size = table.typeSizeBytes(g.ty);
        // A cached aggregate lies at its type's alignment, which `@align`
        // can exceed.
        if (!builds and kindOf(table, g.ty) == .aggregate and g.alignment == null) {
            if (self.global_cache.get(idx)) |value| {
                self.recordGlobalInstance(value, size, gid, .settled);
                self.global_addr_cache.put(idx, value) catch @panic("comptime VM: out of memory (global address cache)");
                return value;
            }
        }
        const alignment = g.alignment orelse table.typeAlignBytes(g.ty);
        if (alignment > max_builtin_alloc) return self.failMsg(align_cap_msg);
        const addr = self.machine.allocBytes(size, alignment);
        const state: GlobalInstance.State = if (builds) .building else if (g.init_val) |iv| blk: {
            try self.layoutConst(table, iv, g.ty, addr);
            break :blk .settled;
        } else if (self.global_cache.get(idx)) |word| blk: {
            try self.writeField(table, addr, g.ty, word);
            break :blk .settled;
        } else if (g.comptime_func != null) .unset else .settled;
        self.recordGlobalInstance(addr, size, gid, state);
        self.global_addr_cache.put(idx, addr) catch @panic("comptime VM: out of memory (global address cache)");
        return addr;
    }

    /// Note that `size` bytes at `base` ARE declared global `gid`'s comptime
    /// instance, so an escaping pointer to them relocates instead of copying.
    fn recordGlobalInstance(self: *Vm, base: Addr, size: usize, gid: inst_mod.GlobalId, state: GlobalInstance.State) void {
        for (self.global_instances.items) |gi| if (gi.base == base) return;
        self.global_instances.append(self.gpa, .{ .base = base, .size = size, .gid = gid, .state = state }) catch
            @panic("comptime VM: out of memory (global instances)");
        if (state != .settled) self.open_instances += 1;
    }

    /// Global `gid`'s instance in this evaluation, if it has one.
    fn instanceOf(self: *Vm, gid: inst_mod.GlobalId) ?*GlobalInstance {
        const base = self.global_addr_cache.get(gid.index()) orelse return null;
        for (self.global_instances.items) |*gi| if (gi.base == base) return gi;
        return null;
    }

    fn settle(self: *Vm, gi: *GlobalInstance) void {
        if (gi.state == .settled) return;
        gi.state = .settled;
        self.open_instances -= 1;
    }

    /// The declared global whose instance `addr` falls in, if any.
    fn globalInstanceAt(self: *Vm, addr: Addr) ?GlobalInstance {
        for (self.global_instances.items) |gi| {
            if (addr >= gi.base and addr < gi.base + @max(gi.size, 1)) return gi;
        }
        return null;
    }

    /// Run `func` with `args` (one `Reg` word each, in param order) and return its
    /// result word, an aggregate result in fresh memory. `ret_void` / falling off a
    /// block with no terminator yields 0.
    pub fn run(self: *Vm, func: *const Function, args: []const Reg) Error!Reg {
        return self.runInto(func, args, null);
    }

    /// `run`, copying an aggregate result into `ret_slot` when one is given: the
    /// frame's own slots pass to later frames on return.
    fn runInto(self: *Vm, func: *const Function, args: []const Reg, ret_slot: ?Addr) Error!Reg {
        if (self.depth >= max_depth) {
            self.detail = "comptime VM: call recursion too deep";
            return error.Unsupported;
        }
        self.depth += 1;
        defer self.depth -= 1;

        // The Ref index space is flat: params first, then every block's
        // instructions in block order (each `block.first_ref` is its base). Size
        // the register file + a parallel Ref→type map to it.
        var total: usize = func.params.len;
        for (func.blocks.items) |blk| total += blk.insts.items.len;

        const ref_types = self.gpa.alloc(TypeId, total) catch @panic("comptime VM: out of memory (ref types)");
        defer self.gpa.free(ref_types);
        for (func.params, 0..) |p, i| ref_types[i] = p.ty;
        for (func.blocks.items) |blk| {
            for (blk.insts.items, 0..) |ins, j| ref_types[@as(usize, blk.first_ref) + j] = ins.ty;
        }

        var frame = Frame.init(self.gpa, total);
        defer frame.deinit();
        const live_base = self.live_slots.items.len;
        defer self.spareSlots(live_base);
        for (args, 0..) |a, i| frame.set(i, normalizeWord(try self.requireTable(), func.params[i].ty, a));

        var current = BlockId.fromIndex(0);
        // Branch args are passed as Refs (not resolved values): the same frame
        // persists, and a target block's `block_param`s — its first instructions —
        // read the source registers before anything overwrites them (SSA: a block
        // only writes its own Ref range).
        var block_args: []const Ref = &.{};
        while (true) {
            // A malformed branch target (out-of-range block) bails, not panics.
            if (current.index() >= func.blocks.items.len) return self.badRef();
            const blk = &func.blocks.items[current.index()];
            var ref: usize = blk.first_ref;
            var jumped = false;
            for (blk.insts.items) |*ins| {
                if (ins.op == .block_param) {
                    const bp = ins.op.block_param;
                    if (bp.param_index < block_args.len) {
                        const arg = frame.get(block_args[bp.param_index].index());
                        const table = try self.requireTable();
                        frame.set(ref, if (kindOf(table, ins.ty) == .aggregate) try self.copyAggregate(table, arg, ins.ty, self.slotFor(table, &frame, ref, ins.ty)) else arg);
                    }
                    if (frame.bad_ref) return self.badRef();
                    ref += 1;
                    continue;
                }
                const step = self.exec(ins, ref, &frame, ref_types) catch |err| {
                    if ((err == error.DivisionByZero or err == error.IntegerOverflow or err == error.LlvmIntrinsic) and self.fault_loc == null)
                        self.fault_loc = .{ .source_file = func.source_file, .span = ins.span };
                    return err;
                };
                // A malformed IR (an out-of-range / `Ref.none` operand from an
                // unresolved name) flips `frame.bad_ref` instead of panicking — bail.
                if (frame.bad_ref) return self.badRef();
                switch (step) {
                    .value => |w| {
                        frame.set(ref, w);
                        ref += 1;
                    },
                    .jump => |j| {
                        current = j.target;
                        block_args = j.args;
                        jumped = true;
                        break;
                    },
                    .ret => |w| {
                        const table = try self.requireTable();
                        if (kindOf(table, func.ret) != .aggregate) return w;
                        return self.copyAggregate(table, w, func.ret, ret_slot orelse self.machine.allocBytes(table.typeSizeBytes(func.ret), table.typeAlignBytes(func.ret)));
                    },
                    .ret_void => return 0,
                }
            }
            if (!jumped) return 0; // fell off the block with no terminator → void
        }
    }

    const Step = union(enum) {
        value: Reg,
        jump: struct { target: BlockId, args: []const Ref },
        ret: Reg,
        ret_void,
    };

    fn llvmIntrinsicFault(self: *Vm) Error {
        self.detail = "an LLVM intrinsic of the target CPU does not run at compile time";
        return error.LlvmIntrinsic;
    }

    fn exec(self: *Vm, ins: *const Inst, ref: usize, frame: *Frame, ref_types: []const TypeId) Error!Step {
        switch (ins.op) {
            // ── Constants ───────────────────────────────────────
            .const_int => |v| {
                const table = try self.requireTable();
                if (table.isPayloadCarryingChannel(ins.ty)) return .{ .value = try self.channelOf(table, ins.ty, @bitCast(v)) };
                return .{ .value = normalizeWord(table, ins.ty, @bitCast(v)) };
            },
            .const_bool => |v| return .{ .value = @intFromBool(v) },
            .const_float => |v| return .{ .value = @bitCast(v) },
            .const_null => {
                const table = try self.requireTable();
                if (sliceChild(table, ins.ty)) |child| {
                    const addr = self.machine.allocBytes(table.typeSizeBytes(ins.ty), table.typeAlignBytes(ins.ty));
                    try self.writeSliceNull(table, child, addr);
                    return .{ .value = addr };
                }
                return .{ .value = if (highBitChild(table, ins.ty)) |child| table.optionalNullWord(child) else null_addr };
            },
            .const_undef => return .{ .value = null_addr },
            // A `Type` literal: the 8-byte handle is the `TypeId` index in a word
            // (the `.type_value` representation). `regToValue` maps it back to a
            // `.type_tag` Value.
            .const_type => |tid| return .{ .value = @as(Reg, tid.index()) },
            // An open set's layout: the members declared anywhere in the
            // program decide it, so the number is readable only once the sets
            // froze. Before that the evaluation AWAITS the freeze rather than
            // reading a size a later member would contradict.
            .open_set_layout => |q| {
                const module = self.module orelse return self.failMsg("comptime VM: an open set's layout needs a module");
                if (settledSetLayout(module, q)) |v| return .{ .value = @bitCast(v) };
                _ = self.awaitFact(.{ .measured = q.measured });
                if (settledSetLayout(module, q)) |v| return .{ .value = @bitCast(v) };
                return self.failFmt("comptime VM: the layout of '{s}' is not final — an open set's members are declared anywhere in the program, so its size exists only once they all are", .{module.types.typeName(q.measured)});
            },
            // A member's tag: the dense numbering is assigned at the freeze, and
            // a late member RENUMBERS the space, so there is nothing symbolic to
            // answer with beforehand.
            .open_set_tag_of => |t| {
                const module = self.module orelse return self.failMsg("comptime VM: an open set's tag needs a module");
                if (!module.open_sets_final)
                    _ = self.awaitFact(.{ .measured = t.set });
                if (!module.open_sets_final)
                    return self.failFmt("comptime VM: the tags of '{s}' are not numbered yet — an open set's tag space is assigned when the sets freeze, and a member admitted later renumbers it", .{module.types.typeName(t.set)});
                const tag = module.open_set_tags.get(.{ .set = t.set, .member = t.member }) orelse
                    return self.failFmt("comptime VM: '{s}' has no tag in '{s}'", .{ module.types.typeName(t.member), module.types.typeName(t.set) });
                return .{ .value = @bitCast(tag) };
            },
            // The member a tag names. The table's rows are written at the freeze
            // too, so the answer comes from the same numbering the rows will
            // carry rather than from the global.
            .open_set_type_id => |t| {
                const module = self.module orelse return self.failMsg("comptime VM: an open set's member type needs a module");
                if (!module.open_sets_final)
                    _ = self.awaitFact(.{ .measured = t.set });
                if (!module.open_sets_final)
                    return self.failFmt("comptime VM: the members of '{s}' are not numbered yet — an open set's tag space is assigned when the sets freeze, and a member admitted later renumbers it", .{module.types.typeName(t.set)});
                const tag: i64 = @bitCast(frame.get(t.tag.index()));
                var it = module.open_set_tags.iterator();
                while (it.next()) |e| {
                    if (e.key_ptr.set == t.set and e.value_ptr.* == tag)
                        return .{ .value = @as(Reg, e.key_ptr.member.index()) };
                }
                return self.failFmt("comptime VM: '{s}' has no member numbered {d}", .{ module.types.typeName(t.set), tag });
            },
            // A conformance row. The rows cover the impls of the whole program,
            // so an evaluation before they are written has no answer: a null
            // row there would claim that no impl exists.
            .conformance_lookup => |t| {
                const module = self.module orelse return self.failMsg("comptime VM: a conformance row needs a module");
                if (!module.conformance_rows_written)
                    return self.failFmt("comptime VM: the conformance table of '{s}' is not written yet — its rows cover the impls of the whole program, so a run-time 'is' or 'as?' on an interface answers only once every impl is declared", .{module.types.typeName(t.contract)});
                const tag: i64 = @bitCast(frame.get(t.tag.index()));
                const g = module.globals.items[t.table.index()];
                const init_val = g.init_val orelse return .{ .value = 0 };
                const rows = switch (init_val) {
                    .aggregate => |a| a,
                    else => return .{ .value = 0 },
                };
                if (tag < 0 or @as(usize, @intCast(tag)) >= rows.len) return .{ .value = 0 };
                return .{ .value = switch (rows[@intCast(tag)]) {
                    .boolean => |b| @intFromBool(b),
                    .null_val => 0,
                    .global_ref => |vt| try self.evalGlobalAddress(vt),
                    else => 1,
                } };
            },

            // ── Arithmetic ──────────────────────────────────────
            .add, .sub, .mul, .div, .mod => |b| {
                const table = try self.requireTable();
                const tag = std.meta.activeTag(ins.op);
                const l = frame.get(b.lhs.index());
                const r = frame.get(b.rhs.index());
                if (vectorOf(table, ins.ty)) |v| {
                    const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                    const dst = self.slotFor(table, frame, ref, ins.ty);
                    for (0..v.length) |i| {
                        const off = @as(Addr, @intCast(i)) * esz;
                        const li = try self.readField(table, l + off, v.element);
                        const ri = try self.readField(table, r + off, v.element);
                        try self.writeField(table, dst + off, v.element, try self.arith(tag, v.element, li, ri));
                    }
                    return .{ .value = dst };
                }
                return .{ .value = try self.arith(tag, ins.ty, l, r) };
            },
            .bit_and, .bit_or, .bit_xor, .shl, .shr => |b| {
                const table = try self.requireTable();
                const tag = std.meta.activeTag(ins.op);
                const l = frame.get(b.lhs.index());
                const r = frame.get(b.rhs.index());
                if (vectorOf(table, ins.ty)) |v| {
                    const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                    const dst = self.slotFor(table, frame, ref, ins.ty);
                    for (0..v.length) |i| {
                        const off = @as(Addr, @intCast(i)) * esz;
                        const li = try self.readField(table, l + off, v.element);
                        const ri = try self.readField(table, r + off, v.element);
                        const res: Reg = if (v.element == .bool) switch (tag) {
                            .bit_and => (li & ri) & 1,
                            .bit_or => (li | ri) & 1,
                            .bit_xor => (li ^ ri) & 1,
                            else => return error.TypeError,
                        } else try self.bitwise(tag, v.element, li, ri);
                        try self.writeField(table, dst + off, v.element, res);
                    }
                    return .{ .value = dst };
                }
                return .{ .value = try self.bitwise(tag, ins.ty, l, r) };
            },
            .bit_not => |u| {
                const table = try self.requireTable();
                const x = frame.get(u.operand.index());
                if (vectorOf(table, ins.ty)) |v| {
                    const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                    const dst = self.slotFor(table, frame, ref, ins.ty);
                    for (0..v.length) |i| {
                        const off = @as(Addr, @intCast(i)) * esz;
                        const xi = try self.readField(table, x + off, v.element);
                        const res: Reg = if (v.element == .bool)
                            @intFromBool(xi == 0)
                        else
                            normalizeWord(table, v.element, ~xi);
                        try self.writeField(table, dst + off, v.element, res);
                    }
                    return .{ .value = dst };
                }
                return .{ .value = normalizeWord(table, ins.ty, ~x) };
            },
            .neg => |u| {
                const table = try self.requireTable();
                const x = frame.get(u.operand.index());
                if (vectorOf(table, ins.ty)) |v| {
                    const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                    const dst = self.slotFor(table, frame, ref, ins.ty);
                    for (0..v.length) |i| {
                        const off = @as(Addr, @intCast(i)) * esz;
                        const xi = try self.readField(table, x + off, v.element);
                        const res: Reg = if (isFloat(v.element))
                            floatWord(v.element, -@as(f64, @bitCast(xi)))
                        else
                            (try self.intLayout(v.element)).normalize(0 -% xi);
                        try self.writeField(table, dst + off, v.element, res);
                    }
                    return .{ .value = dst };
                }
                if (isFloat(ins.ty)) return .{ .value = @bitCast(-@as(f64, @bitCast(x))) };
                return .{ .value = (try self.intLayout(ins.ty)).normalize(0 -% x) };
            },

            // ── Comparison (operand type drives signedness/kind) ─
            // A channel compares by its member word.
            .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |b| {
                const table = try self.requireTable();
                const tag = std.meta.activeTag(ins.op);
                const lty = try self.refTy(ref_types, b.lhs);
                if (vectorOf(table, lty)) |v| {
                    const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                    const la = frame.get(b.lhs.index());
                    const ra = frame.get(b.rhs.index());
                    const dst = self.slotFor(table, frame, ref, ins.ty);
                    for (0..v.length) |i| {
                        const off = @as(Addr, @intCast(i)) * esz;
                        const li = try self.readField(table, la + off, v.element);
                        const ri = try self.readField(table, ra + off, v.element);
                        try self.machine.writeWord(dst + @as(Addr, @intCast(i)), 1, @intFromBool(try self.cmp(tag, v.element, li, ri)));
                    }
                    return .{ .value = dst };
                }
                const l = try self.memberWord(table, lty, frame.get(b.lhs.index()));
                const r = try self.memberWord(table, try self.refTy(ref_types, b.rhs), frame.get(b.rhs.index()));
                return .{ .value = @intFromBool(try self.cmp(tag, lty, l, r)) };
            },

            // ── Logical (operands already evaluated) ────────────
            .bool_and => |b| return .{ .value = @intFromBool(frame.get(b.lhs.index()) != 0 and frame.get(b.rhs.index()) != 0) },
            .bool_or => |b| return .{ .value = @intFromBool(frame.get(b.lhs.index()) != 0 or frame.get(b.rhs.index()) != 0) },
            .bool_not => |u| return .{ .value = @intFromBool(frame.get(u.operand.index()) == 0) },

            // ── Conversions ─────────────────────────────────────
            .widen, .narrow, .bitcast => |c| {
                const table = try self.requireTable();
                const raw = frame.get(c.operand.index());
                if (ins.op == .bitcast) {
                    const from_k = kindOf(table, c.from);
                    const to_k = kindOf(table, c.to);
                    if (from_k == .aggregate and to_k == .aggregate) {
                        const dst = self.slotFor(table, frame, ref, c.to);
                        const n = @min(table.typeSizeBytes(c.from), table.typeSizeBytes(c.to));
                        if (n > 0) @memcpy(try self.machine.bytes(dst, n), try self.machine.bytes(raw, n));
                        return .{ .value = dst };
                    }
                    if (from_k == .aggregate and to_k == .word) {
                        return .{ .value = try self.readField(table, raw, c.to) };
                    }
                    if (from_k == .word and to_k == .aggregate) {
                        const dst = self.slotFor(table, frame, ref, c.to);
                        try self.writeField(table, dst, c.from, raw);
                        return .{ .value = dst };
                    }
                } else if (vectorOf(table, c.from)) |fv| if (vectorOf(table, c.to)) |tv| {
                    if (fv.length == tv.length) {
                        const fsz: Addr = @intCast(table.typeSizeBytes(fv.element));
                        const tsz: Addr = @intCast(table.typeSizeBytes(tv.element));
                        const dst = self.slotFor(table, frame, ref, c.to);
                        for (0..fv.length) |i| {
                            const lane = try self.readField(table, raw + @as(Addr, @intCast(i)) * fsz, fv.element);
                            const conv: Reg = if (isFloat(fv.element) and isFloat(tv.element))
                                floatWord(tv.element, @bitCast(lane))
                            else if (table.integerLayout(fv.element)) |fl|
                                if (table.integerLayout(tv.element)) |tl| tl.normalize(fl.normalize(lane)) else lane
                            else
                                lane;
                            try self.writeField(table, dst + @as(Addr, @intCast(i)) * tsz, tv.element, conv);
                        }
                        return .{ .value = dst };
                    }
                };
                if (table.isPayloadCarryingChannel(c.to)) return .{ .value = try self.channelRetype(table, raw, c.from, c.to) };
                if (table.isPayloadCarryingChannel(c.from)) return .{ .value = normalizeWord(table, c.to, try self.memberWord(table, c.from, raw)) };
                if (isFloat(c.from) and isFloat(c.to)) return .{ .value = floatWord(c.to, @bitCast(raw)) };
                if (table.integerLayout(c.from)) |from| {
                    if (table.integerLayout(c.to)) |to| return .{ .value = to.normalize(from.normalize(raw)) };
                }
                return .{ .value = raw };
            },
            .int_to_float => |c| {
                const table = try self.requireTable();
                if (vectorOf(table, c.from)) |fv| if (vectorOf(table, c.to)) |tv| {
                    if (fv.length == tv.length) {
                        const from = try self.intLayout(fv.element);
                        const fsz: Addr = @intCast(table.typeSizeBytes(fv.element));
                        const tsz: Addr = @intCast(table.typeSizeBytes(tv.element));
                        const src = frame.get(c.operand.index());
                        const dst = self.slotFor(table, frame, ref, c.to);
                        for (0..fv.length) |i| {
                            const lane = try self.readField(table, src + @as(Addr, @intCast(i)) * fsz, fv.element);
                            const value = types.floatFromInt(from.int(from.normalize(lane)), tv.element);
                            try self.writeField(table, dst + @as(Addr, @intCast(i)) * tsz, tv.element, @bitCast(value));
                        }
                        return .{ .value = dst };
                    }
                };
                const from = try self.intLayout(c.from);
                const value = types.floatFromInt(from.int(from.normalize(frame.get(c.operand.index()))), c.to);
                return .{ .value = @bitCast(value) };
            },
            .float_to_int => |c| {
                const table = try self.requireTable();
                if (vectorOf(table, c.from)) |fv| if (vectorOf(table, c.to)) |tv| {
                    if (fv.length == tv.length) {
                        const to = try self.intLayout(tv.element);
                        const fsz: Addr = @intCast(table.typeSizeBytes(fv.element));
                        const tsz: Addr = @intCast(table.typeSizeBytes(tv.element));
                        const src = frame.get(c.operand.index());
                        const dst = self.slotFor(table, frame, ref, c.to);
                        for (0..fv.length) |i| {
                            const value: f64 = @bitCast(try self.readField(table, src + @as(Addr, @intCast(i)) * fsz, fv.element));
                            const raw = to.truncFloat(value) orelse
                                return self.failFmt("{f} is out of range for '{s}'", .{ types.FloatText{ .value = value }, table.typeName(tv.element) });
                            try self.writeField(table, dst + @as(Addr, @intCast(i)) * tsz, tv.element, raw);
                        }
                        return .{ .value = dst };
                    }
                };
                const to = try self.intLayout(c.to);
                const value: f64 = @bitCast(frame.get(c.operand.index()));
                const raw = to.truncFloat(value) orelse
                    return self.failFmt("{f} is out of range for '{s}'", .{ types.FloatText{ .value = value }, table.typeName(c.to) });
                return .{ .value = raw };
            },

            // ── Memory + structs (flat layout, target-aware) ────
            .alloca => |allocation| {
                const table = try self.requireTable();
                if (allocation.alignment > max_builtin_alloc) return self.failMsg(align_cap_msg);
                return .{ .value = self.machine.allocBytes(table.typeSizeBytes(allocation.ty), allocation.alignment) };
            },
            .load => |u| {
                const table = try self.requireTable();
                return .{ .value = try self.loadValue(table, frame.get(u.operand.index()), ins.ty, frame, ref) };
            },
            .store => |s| {
                const table = try self.requireTable();
                const vty = if (s.val_ty != .void) s.val_ty else (try self.refTy(ref_types, s.val));
                try self.storeAt(table, frame.get(s.ptr.index()), vty, frame.get(s.val.index()));
                return .{ .value = 0 }; // store has a void result but still occupies a Ref slot
            },
            // Volatile constrains the OPTIMIZER, and the interp runs the ops it
            // is given — so a volatile access is an ordinary load/store here.
            .volatile_load => |u| {
                const table = try self.requireTable();
                return .{ .value = try self.loadValue(table, frame.get(u.operand.index()), ins.ty, frame, ref) };
            },
            .volatile_store => |s| {
                const table = try self.requireTable();
                const vty = if (s.val_ty != .void) s.val_ty else (try self.refTy(ref_types, s.val));
                try self.storeAt(table, frame.get(s.ptr.index()), vty, frame.get(s.val.index()));
                return .{ .value = 0 };
            },
            // Comptime is single-threaded, so seq_cst is trivially satisfied —
            // atomic load/store are ordinary load/store here (the ordering is
            // a no-op at comptime). Mirrors the design (§3): the interp needs no
            // atomics machinery.
            .atomic_load => |a| {
                const table = try self.requireTable();
                return .{ .value = try self.loadValue(table, frame.get(a.ptr.index()), ins.ty, frame, ref) };
            },
            .atomic_store => |a| {
                const table = try self.requireTable();
                const vty = if (a.val_ty != .void) a.val_ty else (try self.refTy(ref_types, a.val));
                try self.storeAt(table, frame.get(a.ptr.index()), vty, frame.get(a.val.index()));
                return .{ .value = 0 };
            },
            // RMW at comptime (single-thread): load old, compute new, store new,
            // return old — the ordering is a no-op. min/max pick signed vs
            // unsigned compare from the value type.
            .atomic_rmw => |a| {
                const table = try self.requireTable();
                const vty = if (a.val_ty != .void) a.val_ty else ins.ty;
                try self.touch(frame.get(a.ptr.index()), table.typeSizeBytes(vty), .read);
                const old = try self.readField(table, frame.get(a.ptr.index()), ins.ty);
                const operand = frame.get(a.operand.index());
                const new_val: Reg = switch (a.kind) {
                    .add => old +% operand,
                    .sub => old -% operand,
                    .@"and" => old & operand,
                    .@"or" => old | operand,
                    .xor => old ^ operand,
                    .min, .max => blk: {
                        // `Reg` is u64, so `@max`/`@min` on it is an UNSIGNED
                        // compare. For a signed type, reinterpret as i64 first so
                        // a negative value loses to a positive one — matching LLVM
                        // `atomicrmw min`/`max` (signed) and the emit side.
                        const want_max = a.kind == .max;
                        if (table.isUnsignedInt(vty)) {
                            break :blk if (want_max) @max(old, operand) else @min(old, operand);
                        }
                        const so: i64 = @bitCast(old);
                        const sp: i64 = @bitCast(operand);
                        break :blk @bitCast(if (want_max) @max(so, sp) else @min(so, sp));
                    },
                    .xchg => operand, // swap: new value IS the operand
                };
                try self.writeField(table, frame.get(a.ptr.index()), vty, new_val);
                return .{ .value = old };
            },
            // Compare-exchange at comptime (single-thread): read actual, compare
            // to cmp, and on equality store new. The ordering is a no-op; `weak`
            // behaves as a strong exchange (no spurious failure with one thread).
            // Result is `?T` (ins.ty): SUCCESS → none, FAILURE → some(actual).
            // T is an integer or an optional pointer, so the optional is a
            // high-bit word or payload@0 + has_value flag — exactly like the
            // `optional_wrap` arm below.
            .atomic_cmpxchg => |a| {
                const table = try self.requireTable();
                const elem_ty = if (a.val_ty != .void) a.val_ty else return self.failMsg("comptime compare_exchange: missing element type");
                const ptr = frame.get(a.ptr.index());
                try self.touch(ptr, table.typeSizeBytes(elem_ty), .read);
                const actual = try self.readField(table, ptr, elem_ty);
                const cmp_val = frame.get(a.cmp.index());
                const success = actual == cmp_val;
                if (success) try self.writeField(table, ptr, elem_ty, frame.get(a.new.index()));
                const opt_ty = ins.ty; // ?T
                if (table.optionalShape(elem_ty) == .high_bit)
                    return .{ .value = if (success) table.optionalNullWord(elem_ty) else table.integerLayout(elem_ty).?.storageWord(actual) };
                // Build the `?T` result in VM memory.
                const addr = self.machine.allocBytes(table.typeSizeBytes(opt_ty), table.typeAlignBytes(opt_ty));
                // writeWord(addr, SIZE, val): write the 1-byte has_value flag
                // EXPLICITLY (size=1) — never rely on alloc zero-init for the
                // success/null case (a size=0 write is a no-op, correct only by
                // accident; REJECTED-PATTERNS "coincidentally correct").
                const has_value_off = addr + table.typeSizeBytes(elem_ty);
                if (success) {
                    try self.machine.writeWord(has_value_off, 1, 0); // has_value = 0 (null)
                } else {
                    try self.writeField(table, addr, elem_ty, actual); // payload = actual
                    try self.machine.writeWord(has_value_off, 1, 1); // has_value = 1
                }
                return .{ .value = addr };
            },
            // A fence is a no-op at comptime (single-thread → nothing to order).
            .atomic_fence => return .{ .value = 0 },
            .struct_init => |agg| {
                const table = try self.requireTable();
                const sty = ins.ty;
                // A slice, `any` and a closure are TWO-WORD aggregates
                // (`{ptr@0, len@8}` / `{tag@0, value@8}` / `{fnPtr@0, env@8}`) —
                // a literal like `.{ ptr = p, len = n }` struct_inits one. Lay
                // each operand as an 8-byte word; the other builtins have no
                // aggregate literal form.
                if (sty == .any or table.sliceInfoOf(sty) != null or table.get(sty) == .closure) {
                    const a = self.machine.allocBytes(16, 8);
                    for (agg.fields, 0..) |fr, i| {
                        if (i >= 2) break;
                        try self.machine.writeWord(a + @as(Addr, @intCast(i)) * 8, 8, frame.get(fr.index()));
                    }
                    return .{ .value = a };
                }
                if (sty.isBuiltin()) return self.failMsg("comptime VM: struct_init at a builtin result type");
                const addr = self.machine.allocBytes(table.typeSizeBytes(sty), table.typeAlignBytes(sty));
                // `struct_init` is the generic aggregate-literal op — its result
                // type may be a struct, an ARRAY (e.g. `EnumVariant.[ … ]`), or a
                // tuple. Lay each operand out at the matching offset; bail loudly on
                // any other shape (never a `.@"struct"`-union-access panic).
                switch (table.get(sty)) {
                    .@"struct" => |s| for (s.fields, 0..) |f, i| {
                        if (i >= agg.fields.len) break;
                        try self.writeField(table, addr + fieldOffset(table, sty, @intCast(i)), f.ty, frame.get(agg.fields[i].index()));
                    },
                    .array => |a| {
                        const esz: Addr = @intCast(table.typeSizeBytes(a.element));
                        for (agg.fields, 0..) |fr, i| try self.writeField(table, addr + @as(Addr, @intCast(i)) * esz, a.element, frame.get(fr.index()));
                    },
                    .vector => |v| {
                        const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                        for (agg.fields, 0..) |fr, i| try self.writeField(table, addr + @as(Addr, @intCast(i)) * esz, v.element, frame.get(fr.index()));
                    },
                    .failable => |f| {
                        const n = table.failableValueSlotCount(f);
                        for (agg.fields, 0..) |fr, i| {
                            const fty = if (i < n) table.failableValueSlotType(f, i) else f.err;
                            try self.writeField(table, addr + fieldOffset(table, sty, @intCast(i)), fty, frame.get(fr.index()));
                        }
                    },
                    else => return self.failMsg("comptime VM: struct_init at a non-aggregate result type"),
                }
                return .{ .value = addr };
            },
            .struct_get => |fa| {
                const table = try self.requireTable();
                const sty = try self.aggType(table, fa, ref_types);
                // For a real struct the field type comes from the table; for a
                // string/slice fat-pointer base ({ptr,len}) the result type IS the
                // field type (`ins.ty`).
                const fty = if (!sty.isBuiltin() and table.get(sty) == .@"struct")
                    table.get(sty).@"struct".fields[fa.field_index].ty
                else
                    ins.ty;
                return .{ .value = try self.readField(table, frame.get(fa.base.index()) + fieldOffset(table, sty, fa.field_index), fty) };
            },
            .struct_gep => |fa| {
                const table = try self.requireTable();
                const sty = try self.aggType(table, fa, ref_types);
                return .{ .value = frame.get(fa.base.index()) + fieldOffset(table, sty, fa.field_index) };
            },
            .union_get => |fa| {
                const table = try self.requireTable();
                const at = frame.get(fa.base.index()) + try self.memberAreaOffset(table, try self.aggType(table, fa, ref_types));
                return .{ .value = try self.loadValue(table, at, ins.ty, frame, ref) };
            },
            .union_gep => |fa| {
                const table = try self.requireTable();
                return .{ .value = frame.get(fa.base.index()) + try self.memberAreaOffset(table, try self.aggType(table, fa, ref_types)) };
            },

            // ── Arrays (contiguous, elem-size stride) ───────────
            .index_get => |b| {
                const table = try self.requireTable();
                const addr = try self.elemAddr(table, (try self.refTy(ref_types, b.lhs)), frame.get(b.lhs.index()), frame.get(b.rhs.index()), table.typeSizeBytes(ins.ty));
                return .{ .value = try self.loadValue(table, addr, ins.ty, frame, ref) };
            },
            .index_gep => |b| {
                const table = try self.requireTable();
                const elem_ty = pointeeOf(table, ins.ty);
                return .{ .value = try self.elemAddr(table, (try self.refTy(ref_types, b.lhs)), frame.get(b.lhs.index()), frame.get(b.rhs.index()), table.typeSizeBytes(elem_ty)) };
            },
            .length => |u| {
                const table = try self.requireTable();
                const oty = (try self.refTy(ref_types, u.operand));
                switch (table.get(oty)) {
                    .array => |a| return .{ .value = a.length },
                    .vector => |v| return .{ .value = v.length },
                    .slice => return .{ .value = try self.sliceLen(table, oty, frame.get(u.operand.index())) },
                    else => {},
                }
                self.detail = "comptime VM: length() on a non-array/slice/string operand";
                return error.Unsupported;
            },

            // ── Slices + strings ({ptr,len} fat pointers) ───────
            .const_string => |sid| {
                const table = try self.requireTable();
                const text = table.getString(sid);
                const data = self.machine.allocBytes(text.len + 1, 1); // +1: NUL (zero-init)
                if (text.len > 0) @memcpy(try self.machine.bytes(data, text.len), text);
                // An array-typed literal IS its storage; the decayed form is
                // the {ptr, len} view over the same bytes.
                if (table.get(ins.ty) == .array) return .{ .value = data };
                return .{ .value = try self.makeSlice(table, ins.ty, data, text.len) };
            },
            .data_ptr => |u| {
                const table = try self.requireTable();
                const oty = (try self.refTy(ref_types, u.operand));
                switch (table.get(oty)) {
                    .slice => return .{ .value = try self.sliceData(table, frame.get(u.operand.index())) },
                    // An array value IS the address of its storage.
                    .array => return .{ .value = frame.get(u.operand.index()) },
                    else => {},
                }
                self.detail = "comptime VM: .ptr (data_ptr) on a non-slice/string/array operand";
                return error.Unsupported;
            },
            .array_to_slice => |u| {
                const table = try self.requireTable();
                var aty = (try self.refTy(ref_types, u.operand));
                if (!aty.isBuiltin() and table.get(aty) == .pointer) aty = table.get(aty).pointer.pointee;
                if (aty.isBuiltin() or table.get(aty) != .array) {
                    self.detail = "comptime VM: array_to_slice on a non-array operand";
                    return error.Unsupported;
                }
                return .{ .value = try self.makeSlice(table, ins.ty, frame.get(u.operand.index()), table.get(aty).array.length) };
            },
            .subslice => |s| {
                const table = try self.requireTable();
                const base = frame.get(s.base.index());
                const lo: u64 = @bitCast(frame.get(s.lo.index()));
                const hi: u64 = @bitCast(frame.get(s.hi.index()));
                const bty = if (s.base_ty != .void) s.base_ty else (try self.refTy(ref_types, s.base));
                var elem: TypeId = .u8;
                var data: Addr = base;
                switch (table.get(bty)) {
                    .array => |a| elem = a.element,
                    // `[*]T` (a List's `items` field) / `*T`: the base IS the
                    // data pointer; subslicing yields `{ base + lo, hi - lo }`.
                    .many_pointer => |mp| elem = mp.element,
                    .pointer => |p| elem = p.pointee,
                    .slice => |sl| {
                        elem = sl.element;
                        data = try self.sliceData(table, base);
                    },
                    else => {
                        self.detail = "comptime VM: subslice on a non-array/slice base";
                        return error.Unsupported;
                    },
                }
                const esz: u64 = @intCast(table.typeSizeBytes(elem));
                return .{ .value = try self.makeSlice(table, ins.ty, data +% lo *% esz, hi - lo) };
            },
            .str_eq, .str_ne => |sc| {
                const table = try self.requireTable();
                const lb = frame.get(sc.lhs.index());
                const rb = frame.get(sc.rhs.index());
                const lty = try self.refTy(ref_types, sc.lhs);
                const rty = try self.refTy(ref_types, sc.rhs);
                const ln: usize = @intCast(try self.sliceLen(table, lty, lb) * sc.elem_size);
                const rn: usize = @intCast(try self.sliceLen(table, rty, rb) * sc.elem_size);
                try self.touch(try self.sliceData(table, lb), ln, .read);
                try self.touch(try self.sliceData(table, rb), rn, .read);
                const ls = try self.machine.bytes(try self.sliceData(table, lb), ln);
                const rs = try self.machine.bytes(try self.sliceData(table, rb), rn);
                const eq = std.mem.eql(u8, ls, rs);
                return .{ .value = @intFromBool(if (std.meta.activeTag(ins.op) == .str_eq) eq else !eq) };
            },

            // ── Optionals ───────────────────────────────────────
            .optional_wrap => |u| {
                const table = try self.requireTable();
                const child = table.get(ins.ty).optional.child; // ins.ty is ?T
                const val = frame.get(u.operand.index());
                switch (table.optionalShape(child)) {
                    .pointer_word => return .{ .value = val },
                    // A zeroed slice can be a bare `null_addr`, which a slice
                    // optional reads as absent: it gets zeroed storage.
                    .slice => return .{ .value = if (val == null_addr) self.machine.allocBytes(table.typeSizeBytes(child), table.typeAlignBytes(child)) else val },
                    .high_bit => return .{ .value = table.integerLayout(child).?.storageWord(val) },
                    .flag => {},
                }
                const addr = self.machine.allocBytes(table.typeSizeBytes(ins.ty), table.typeAlignBytes(ins.ty));
                try self.writeField(table, addr, child, val); // payload @ 0
                try self.machine.writeWord(addr + table.typeSizeBytes(child), 1, 1); // has_value flag = 1
                return .{ .value = addr };
            },
            .optional_unwrap => |u| {
                const table = try self.requireTable();
                const opt_ty = (try self.refTy(ref_types, u.operand));
                const v = frame.get(u.operand.index());
                if (!try self.optHas(table, opt_ty, v)) {
                    self.detail = "comptime VM: unwrap of a null optional";
                    return error.TypeError;
                }
                const child = table.get(opt_ty).optional.child;
                return .{ .value = try self.optPayload(table, child, v) };
            },
            .optional_has_value => |u| {
                const table = try self.requireTable();
                return .{ .value = @intFromBool(try self.optHas(table, (try self.refTy(ref_types, u.operand)), frame.get(u.operand.index()))) };
            },
            .optional_coalesce => |b| {
                const table = try self.requireTable();
                const opt_ty = (try self.refTy(ref_types, b.lhs));
                const v = frame.get(b.lhs.index());
                if (try self.optHas(table, opt_ty, v)) {
                    const child = table.get(opt_ty).optional.child;
                    return .{ .value = try self.optPayload(table, child, v) };
                }
                return .{ .value = frame.get(b.rhs.index()) };
            },

            // ── Enums: a payloadless enum's value IS its tag; a payload enum's
            // value is the address of its `{ tag, payload }` bytes, a
            // payload-carrying channel's of its `{ member, payload }` bytes ──
            .enum_init => |ei| {
                const uty = ins.ty;
                const table = try self.requireTable();
                if (table.isPayloadCarryingChannel(uty)) {
                    const addr = try self.channelOf(table, uty, @bitCast(ei.tag));
                    if (!ei.payload.isNone())
                        try self.writeField(table, addr + member_bytes, try self.refTy(ref_types, ei.payload), frame.get(ei.payload.index()));
                    return .{ .value = addr };
                }
                const is_union = !uty.isBuiltin() and table.get(uty) == .@"enum" and table.get(uty).@"enum".hasPayload();
                if (ei.payload.isNone() and !is_union) return .{ .value = @as(Reg, @bitCast(ei.tag)) };
                // Payload enum { tag@0, payload@tag_size } — `{ header, payload words }`
                // in the LLVM layout (see backend/llvm/types.zig). Allocate the
                // whole value (zeroed: the payload area is max-payload sized, so a
                // smaller variant leaves the tail zero), write the tag at offset 0,
                // and copy the payload bytes in at `tag_size`; a payloadless
                // variant leaves the area zero.
                if (!is_union)
                    return self.failMsg("comptime VM: enum_init-with-payload on a payload-free result type not supported");
                const tu = table.get(uty).@"enum";
                // The simple `{ header(tag)@0, payload@tag_size }` layout
                // assumed below holds ONLY for a tag-headed enum. A stated layout
                // is the layout STRUCT (header from all-but-last fields, payload =
                // last field) — different offsets — so bail loudly rather than
                // write the payload to the wrong place.
                if (tu.layout != null)
                    return self.failMsg("comptime VM: enum_init on an enum with a stated layout not yet ported (layout differs)");
                const size = table.typeSizeBytes(uty);
                const addr = self.machine.allocBytes(size, table.typeAlignBytes(uty));
                @memset(try self.machine.bytes(addr, size), 0);
                try self.writeField(table, addr, tu.tag_type, @as(Reg, @bitCast(ei.tag)));
                if (!ei.payload.isNone()) {
                    const tag_size: Addr = @intCast(table.typeSizeBytes(tu.tag_type));
                    const payload_ty = try self.refTy(ref_types, ei.payload);
                    try self.writeField(table, addr + tag_size, payload_ty, frame.get(ei.payload.index()));
                }
                return .{ .value = addr };
            },
            .enum_tag => |u| {
                const oty = (try self.refTy(ref_types, u.operand));
                const v = frame.get(u.operand.index());
                if (oty.isBuiltin()) return .{ .value = v }; // already an integer tag
                const table = try self.requireTable();
                if (table.get(oty) == .@"error") return .{ .value = try self.memberWord(table, oty, v) };
                if (table.get(oty) == .@"enum") {
                    const tu = table.get(oty).@"enum";
                    if (!tu.hasPayload()) return .{ .value = v }; // the word IS the tag
                    // `{ tag@0, payload@tag_size }` — read the tag word from the
                    // value's address. A stated layout lays the tag out
                    // differently (it's a field of the layout struct), so bail
                    // rather than read the wrong bytes.
                    if (tu.layout != null) {
                        self.detail = "comptime VM: enum_tag on an enum with a stated layout not yet ported (layout differs)";
                        return error.Unsupported;
                    }
                    return .{ .value = try self.readField(table, v, tu.tag_type) };
                }
                self.detail = "comptime VM: enum_tag on an unexpected operand type";
                return error.Unsupported;
            },
            // Extract an enum's active payload — the bytes at `tag_size`, read
            // as the variant's payload type. Mirrors the `enum_init` write
            // layout (`{ tag@0, payload@tag_size }`). The match-arm
            // capture binding (`case .v: |x|`) uses this.
            .enum_payload => |fa| {
                const oty = (try self.refTy(ref_types, fa.base));
                const base = frame.get(fa.base.index());
                const table = try self.requireTable();
                if (table.isPayloadCarryingChannel(oty)) return .{ .value = try self.readField(table, base + member_bytes, ins.ty) };
                if (oty.isBuiltin() or table.get(oty) != .@"enum" or !table.get(oty).@"enum".hasPayload()) {
                    self.detail = "comptime VM: enum_payload on a payload-free operand";
                    return error.Unsupported;
                }
                const tu = table.get(oty).@"enum";
                if (tu.layout != null) {
                    self.detail = "comptime VM: enum_payload on an enum with a stated layout not yet ported (layout differs)";
                    return error.Unsupported;
                }
                if (fa.field_index >= tu.variants.len)
                    return self.failMsg("comptime VM: enum_payload variant index out of range");
                const payload_ty = tu.variants[fa.field_index].payload;
                const tag_size: Addr = @intCast(table.typeSizeBytes(tu.tag_type));
                return .{ .value = try self.readField(table, base + tag_size, payload_ty) };
            },

            // `@comptime.active` — always true on the comptime VM (folds to false in
            // compiled code).
            .is_comptime => return .{ .value = @as(Reg, 1) },

            // A comptime return-trace frame: pack `(func_id << 32 | span.start)`
            // from the top of the call chain. The
            // failable-propagation lowering feeds this to `sx_trace_push`.
            .trace_frame => {
                const fid: u64 = if (self.call_stack.items.len > 0) self.call_stack.items[self.call_stack.items.len - 1].index() else 0;
                return .{ .value = (fid << 32) | @as(u64, ins.span.start) };
            },
            // Dump the comptime call-frame chain (`trace.printInterpreterFrames`) —
            // walks the active `call_stack` (skipping the last frame, the
            // `printInterpreterFrames` fn itself) and writes `  at <name>` lines
            // straight to fd 1 (consistent with `out`'s now-direct libc `write`).
            .interp_print_frames => {
                const module = self.module orelse return self.failMsg("comptime interp_print_frames: no module");
                @constCast(module).comptime_host_effects = true;
                const n = self.call_stack.items.len;
                if (n <= 1) return .{ .value = null_addr };
                var buf = std.ArrayList(u8).empty;
                defer buf.deinit(self.gpa);
                buf.appendSlice(self.gpa, "comptime call frames (most recent call last):\n") catch return self.failMsg("comptime interp_print_frames: out of memory");
                var i: usize = 0;
                while (i < n - 1) : (i += 1) {
                    const fname = module.types.getString(module.getFunction(self.call_stack.items[i]).name);
                    buf.appendSlice(self.gpa, "  at ") catch return self.failMsg("comptime interp_print_frames: out of memory");
                    buf.appendSlice(self.gpa, fname) catch return self.failMsg("comptime interp_print_frames: out of memory");
                    buf.append(self.gpa, '\n') catch return self.failMsg("comptime interp_print_frames: out of memory");
                }
                _ = std.c.write(1, buf.items.ptr, buf.items.len);
                return .{ .value = null_addr };
            },
            // Unpack a comptime frame `(func_id << 32 | span.start)` and build a
            // `Frame { file, line, col, func, lineText }` aggregate in comptime memory.
            // `ins.ty` is the `Frame` struct, so each field's type/offset comes from
            // the table.
            .trace_resolve => |u| {
                const table = try self.requireTable();
                const module = self.module orelse return self.failMsg("comptime trace_resolve: no module");
                const raw = frame.get(u.operand.index());
                const fid: u32 = @intCast(raw >> 32);
                const offset: u32 = @truncate(raw);
                if (fid >= module.functions.items.len) return self.failMsg("comptime trace_resolve: func id out of range");
                const func = module.getFunction(inst_mod.FuncId.fromIndex(fid));
                const func_name = module.types.getString(func.name);
                const file_full = func.source_file orelse "";
                const file = std.fs.path.basename(file_full);
                var line: i64 = 1;
                var col: i64 = 1;
                var line_text: []const u8 = "";
                if (self.source_map) |sm| {
                    if (sm.get(file_full)) |src| {
                        const loc = errors_mod.SourceLoc.compute(src, offset);
                        line = @intCast(loc.line);
                        col = @intCast(loc.col);
                        line_text = errors_mod.lineAt(src, offset);
                    }
                }
                const fty = ins.ty;
                if (fty.isBuiltin() or table.get(fty) != .@"struct")
                    return self.failMsg("comptime trace_resolve: result type is not a Frame struct");
                const sfields = table.get(fty).@"struct".fields;
                if (sfields.len != 5) return self.failMsg("comptime trace_resolve: Frame struct is not 5 fields");
                const addr = self.machine.allocBytes(table.typeSizeBytes(fty), table.typeAlignBytes(fty));
                // { file, line, col, func, lineText } — positional field order.
                try self.writeField(table, addr + fieldOffset(table, fty, 0), sfields[0].ty, try self.makeStringValue(table, file));
                try self.writeField(table, addr + fieldOffset(table, fty, 1), sfields[1].ty, @bitCast(line));
                try self.writeField(table, addr + fieldOffset(table, fty, 2), sfields[2].ty, @bitCast(col));
                try self.writeField(table, addr + fieldOffset(table, fty, 3), sfields[3].ty, try self.makeStringValue(table, func_name));
                try self.writeField(table, addr + fieldOffset(table, fty, 4), sfields[4].ty, try self.makeStringValue(table, line_text));
                return .{ .value = addr };
            },
            // The member word a live error carries, read through the registry
            // tables. Pure: each builds a `{ptr,len}` string in comptime memory,
            // or hands back a `TypeId` handle.
            .error_member_name_get => |u| {
                const table = try self.requireTable();
                const id: u32 = @intCast(try self.memberWord(table, try self.refTy(ref_types, u.operand), frame.get(u.operand.index())));
                return .{ .value = try self.makeStringValue(table, table.getTagName(id)) };
            },
            .error_name_get => |u| {
                const table = try self.requireTable();
                const id: u32 = @intCast(try self.memberWord(table, try self.refTy(ref_types, u.operand), frame.get(u.operand.index())));
                const q = table.memberQualifiedName(self.gpa, id);
                defer self.gpa.free(q);
                return .{ .value = try self.makeStringValue(table, q) };
            },
            .error_owner_get => |u| {
                const table = try self.requireTable();
                const id: u32 = @intCast(try self.memberWord(table, try self.refTy(ref_types, u.operand), frame.get(u.operand.index())));
                return .{ .value = @intCast(table.memberOwnerType(id).index()) };
            },
            // The live member's payload behind an `any` view. A channel is its
            // member word plus the payload area it reserves, so a channel whose
            // members are all void has no area and views as `void`.
            .error_payload_view => |u| {
                const table = try self.requireTable();
                const operand = frame.get(u.operand.index());
                const chan = try self.refTy(ref_types, u.operand);
                // An `any` operand's data word points at the bytes of the channel it boxes.
                const data = if (chan == .any) try self.machine.readWord(operand, 8) else operand;
                const has_area = if (chan == .any)
                    table.typeSizeBytes(TypeId.fromIndex(@intCast(try self.machine.readWord(operand + 8, 8)))) > member_bytes
                else
                    table.isPayloadCarryingChannel(chan);
                const payload = if (has_area) table.memberPayload(@intCast(try self.machine.readWord(data, member_bytes))) else .void;
                const addr = self.machine.allocBytes(table.typeSizeBytes(.any), table.typeAlignBytes(.any));
                try self.machine.writeWord(addr, 8, if (has_area) data + member_bytes else 0);
                try self.machine.writeWord(addr + 8, 8, @intCast(payload.index()));
                return .{ .value = addr };
            },

            // ── Calls ───────────────────────────────────────────
            // Direct call: resolve the static callee `FuncId` and dispatch.
            .call => |c| {
                if (self.module) |module| if (module.getFunction(c.callee).llvm_intrinsic != null) return self.llvmIntrinsicFault();
                return .{ .value = try self.invoke(c.callee, c.args, frame, ref, ref_types, ins.ty) };
            },
            .call_llvm_intrinsic => return self.llvmIntrinsicFault(),
            // The VM runs on no particular CPU: no feature is known to be there.
            .cpu_has => return .{ .value = 0 },
            // Indirect call: the callee is a `func_ref` value (its `FuncId.index()`
            // as a word) in a register — e.g. an allocator protocol's `alloc_fn`.
            // A null (0) function pointer can't be dispatched → bail.
            .call_indirect => |ci| {
                const w = frame.get(ci.callee.index());
                const fid = funcRefToId(w) orelse {
                    self.detail = "comptime VM: call_indirect through a null function pointer";
                    return error.Unsupported;
                };
                return .{ .value = try self.invoke(fid, ci.args, frame, ref, ref_types, ins.ty) };
            },
            .call_closure => |ci| {
                const module = self.module orelse return self.failMsg("comptime VM: closure call needs a module");
                const table = try self.requireTable();
                const closure_addr = frame.get(ci.callee.index());
                const fid = funcRefToId(try self.machine.readWord(closure_addr, table.pointer_size)) orelse
                    return self.failMsg("comptime VM: closure call through a null function pointer");
                const env = try self.machine.readWord(closure_addr + table.pointer_size, table.pointer_size);
                const callee = module.getFunction(fid);
                const has_ctx = module.has_implicit_ctx;
                const regs = self.gpa.alloc(Reg, ci.args.len + 1) catch @panic("comptime VM: out of memory (closure args)");
                defer self.gpa.free(regs);
                if (has_ctx) {
                    regs[0] = if (ci.args.len > 0) frame.get(ci.args[0].index()) else 0;
                    regs[1] = env;
                    for (ci.args[1..], 0..) |a, i| regs[i + 2] = frame.get(a.index());
                } else {
                    regs[0] = env;
                    for (ci.args, 0..) |a, i| regs[i + 1] = frame.get(a.index());
                }
                self.call_stack.append(self.gpa, fid) catch @panic("comptime VM: out of memory (call stack)");
                defer _ = self.call_stack.pop();
                return .{ .value = try self.runInto(callee, regs, try self.retSlot(frame, ref, ins.ty)) };
            },

            // ── Globals / function values ───────────────────────
            // Read another comptime global by lazily evaluating its init (its
            // `comptime_func` run on this same VM, or a scalar static value),
            // memoized. An aggregate is read as a copy of the instance that
            // `global_addr` hands out.
            .global_get => |gid| {
                const table = try self.requireTable();
                const value = try self.evalGlobal(gid);
                if (kindOf(table, ins.ty) != .aggregate) return .{ .value = value };
                return .{ .value = try self.copyAggregate(table, value, ins.ty, self.slotFor(table, frame, ref, ins.ty)) };
            },
            // `&global` — the global's instance in this evaluation, laid into
            // comptime memory once, holding the value the global's
            // initializer gives it from its first use. The instance is
            // VM-LOCAL: a store through it lands on compile-time state that is
            // discarded, and only an escape relocates the address back to the
            // global's symbol — except in the run wrapper that builds the
            // global, whose stores are the image's bytes. `kDefaultContext`
            // keeps its own materialization (the implicit ctx that every entry
            // frame is handed).
            .global_addr => |gid| {
                const module = self.module orelse return self.failMsg("comptime VM: global_addr needs a module");
                if (gid.index() < module.globals.items.len and
                    std.mem.eql(u8, module.types.getString(module.globals.items[gid.index()].name), "kDefaultContext"))
                {
                    return .{ .value = try self.materializeDefaultContext(module) };
                }
                return .{ .value = try self.evalGlobalAddress(gid) };
            },
            // A function value is its encoded func-ref word (see `funcRefWord`).
            .func_ref => |fid| return .{ .value = funcRefWord(fid) },
            .closure_create => |cc| {
                const table = try self.requireTable();
                const addr = self.machine.allocBytes(table.typeSizeBytes(ins.ty), table.typeAlignBytes(ins.ty));
                try self.machine.writeWord(addr, table.pointer_size, funcRefWord(cc.func));
                const env = if (cc.env == Ref.none) null_addr else frame.get(cc.env.index());
                try self.machine.writeWord(addr + table.pointer_size, table.pointer_size, env);
                return .{ .value = addr };
            },

            // ── Pointers ────────────────────────────────────────
            // `@x` — pass through: an aggregate value already IS its address, and a
            // pointer value is already an address.
            .addr_of => |u| return .{ .value = frame.get(u.operand.index()) },
            // `p.*` — read the pointee (like `load`); `ins.ty` is the pointee type.
            .deref => |u| {
                const table = try self.requireTable();
                return .{ .value = try self.loadValue(table, frame.get(u.operand.index()), ins.ty, frame, ref) };
            },

            // ── Terminators ─────────────────────────────────────
            .br => |b| return .{ .jump = .{ .target = b.target, .args = b.args } },
            .cond_br => |b| {
                const cond = try self.memberWord(try self.requireTable(), try self.refTy(ref_types, b.cond), frame.get(b.cond.index()));
                if (cond != 0) return .{ .jump = .{ .target = b.then_target, .args = b.then_args } };
                return .{ .jump = .{ .target = b.else_target, .args = b.else_args } };
            },
            // Multi-way branch on an integer discriminant: an enum/error tag, or a
            // type-category match where the operand is a `.type_value` whose word IS
            // its `TypeId` index (so the same i64 compare covers both).
            .switch_br => |sb| {
                const table = try self.requireTable();
                const oty = try self.refTy(ref_types, sb.operand);
                const raw = try self.memberWord(table, oty, frame.get(sb.operand.index()));
                const operand: i64 = if (oty == .type_value)
                    table.canonicalType(TypeId.fromIndex(try self.typeIdxOf(raw))).index()
                else
                    @bitCast(raw);
                for (sb.cases) |case| {
                    if (operand == case.value) return .{ .jump = .{ .target = case.target, .args = case.args } };
                }
                if (sb.category_cases.len > 0) {
                    const tid = TypeId.fromIndex(try self.typeIdxOf(@bitCast(operand)));
                    for (sb.category_cases) |case| {
                        if (table.inCategory(tid, case.category)) return .{ .jump = .{ .target = case.target, .args = &.{} } };
                    }
                }
                return .{ .jump = .{ .target = sb.default, .args = sb.default_args } };
            },
            .ret => |u| return .{ .ret = frame.get(u.operand.index()) },
            .ret_void => return .ret_void,

            // The any header stores an address at +0 and its exact TypeId at +8.
            .box_any => |ba| {
                const table = try self.requireTable();
                const sz = table.typeSizeBytes(.any); // 16
                const addr = self.machine.allocBytes(sz, table.typeAlignBytes(.any));
                @memset(try self.machine.bytes(addr, sz), 0);
                try self.machine.writeWord(addr, 8, frame.get(ba.operand.index()));
                try self.machine.writeWord(addr + 8, 8, @as(Reg, ba.source_type.index()));
                return .{ .value = addr };
            },
            // any → T: a typed LOAD through the view's data pointer.
            .unbox_any => |ua| {
                const table = try self.requireTable();
                const base = frame.get(ua.operand.index()); // Addr of the {data, typeId} view
                const data = try self.machine.readWord(base, 8);
                if (kindOf(table, ins.ty) == .unsupported) return self.failMsg("comptime VM: unbox_any to an unsupported target type");
                return .{ .value = try self.loadValue(table, data, ins.ty, frame, ref) };
            },
            // The view's data pointer itself (no load).
            .any_data => |ua| {
                const base = frame.get(ua.operand.index());
                return .{ .value = try self.machine.readWord(base, 8) };
            },
            // Assemble a view from a runtime tag word + address.
            .make_any => |ma| {
                const table = try self.requireTable();
                const sz = table.typeSizeBytes(.any); // 16
                const addr = self.machine.allocBytes(sz, table.typeAlignBytes(.any));
                try self.machine.writeWord(addr, 8, frame.get(ma.data.index()));
                try self.machine.writeWord(addr + 8, 8, frame.get(ma.tag.index()));
                return .{ .value = addr };
            },

            // ── Vectors ─────────────────────────────────────────
            .vec_splat => |u| {
                const table = try self.requireTable();
                const v = vectorOf(table, ins.ty) orelse return self.failMsg("comptime VM: vec_splat on a non-vector result type");
                const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                const raw = frame.get(u.operand.index());
                const lane: Reg = if (v.element == .bool) @intFromBool(raw != 0) else raw;
                const dst = self.slotFor(table, frame, ref, ins.ty);
                for (0..v.length) |i| {
                    try self.writeField(table, dst + @as(Addr, @intCast(i)) * esz, v.element, lane);
                }
                return .{ .value = dst };
            },
            .vec_extract => |b| {
                const table = try self.requireTable();
                const vty = try self.refTy(ref_types, b.lhs);
                const v = vectorOf(table, vty) orelse return self.failMsg("comptime VM: vec_extract on a non-vector operand");
                const idx: i64 = @bitCast(frame.get(b.rhs.index()));
                if (idx < 0 or @as(u64, @intCast(idx)) >= v.length) return error.OutOfBounds;
                const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                const vec_addr = frame.get(b.lhs.index());
                if (vec_addr == null_addr) return .{ .value = 0 };
                return .{ .value = try self.readField(table, vec_addr + @as(Addr, @intCast(idx)) * esz, v.element) };
            },
            .vec_insert => |tri| {
                const table = try self.requireTable();
                const v = vectorOf(table, ins.ty) orelse return self.failMsg("comptime VM: vec_insert on a non-vector result type");
                const idx: i64 = @bitCast(frame.get(tri.b.index()));
                if (idx < 0 or @as(u64, @intCast(idx)) >= v.length) return error.OutOfBounds;
                const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                const dst = self.slotFor(table, frame, ref, ins.ty);
                _ = try self.copyAggregate(table, frame.get(tri.a.index()), ins.ty, dst);
                try self.writeField(table, dst + @as(Addr, @intCast(idx)) * esz, v.element, frame.get(tri.c.index()));
                return .{ .value = dst };
            },

            // Comptime metatype `@` primitives (`@declare`/`@define`). An unmodeled
            // builtin returns null → bail with its name (never a silent default).
            .call_builtin => |bi| {
                if (try self.callBuiltinVm(bi, ins.ty, frame, ref, ref_types)) |r| return .{ .value = r };
                return self.failMissingOp(@tagName(bi.builtin));
            },

            // A store through a module global: the VM reads a local copy and
            // never writes back, so the store has nowhere to land.
            .global_set => return self.failMsg("comptime code cannot mutate a global"),

            .poison => {
                self.reached_recovery = true;
                return self.failMsg("comptime VM: reached a recovery value ('poison') of a site that reported an error");
            },
            .awaiting => {
                self.reached_recovery = true;
                return self.failMsg("comptime VM: reached a value ('awaiting') its fold still awaits");
            },

            // An IR op with no VM arm — never a silent default.
            else => return self.failMissingOp(@tagName(ins.op)),
        }
    }

    fn intLayout(self: *Vm, ty: TypeId) Error!types.IntLayout {
        return (try self.requireTable()).integerLayout(ty) orelse error.TypeError;
    }

    fn normalizeWord(table: *const types.TypeTable, ty: TypeId, raw: Reg) Reg {
        return if (table.wordLayout(ty)) |layout| layout.normalize(raw) else raw;
    }

    fn arith(self: *Vm, tag: OpTag, ty: TypeId, l: Reg, r: Reg) Error!Reg {
        if (isFloat(ty)) {
            const lf: f64 = @bitCast(l);
            const rf: f64 = @bitCast(r);
            const res: f64 = if (ty == .f32) floatArith(f32, tag, @floatCast(lf), @floatCast(rf)) else floatArith(f64, tag, lf, rf);
            return @bitCast(res);
        }
        const layout = try self.intLayout(ty);
        const raw: Reg = switch (tag) {
            .add => l +% r,
            .sub => l -% r,
            .mul => l *% r,
            .div, .mod => blk: {
                if (r == 0) return error.DivisionByZero;
                if (!layout.signed) break :blk if (tag == .div) l / r else l % r;
                const li: i64 = @bitCast(l);
                const ri: i64 = @bitCast(r);
                // The quotient overflows i64, and `@rem` lowers to a divide that traps on it.
                if (li == std.math.minInt(i64) and ri == -1) {
                    if (tag == .div) return error.IntegerOverflow;
                    break :blk 0;
                }
                break :blk @bitCast(if (tag == .div) @divTrunc(li, ri) else @rem(li, ri));
            },
            else => unreachable,
        };
        return layout.normalize(raw);
    }

    fn bitwise(self: *Vm, tag: OpTag, ty: TypeId, l: Reg, r: Reg) Error!Reg {
        const table = try self.requireTable();
        const layout = table.integerLayout(ty);
        const li: i64 = @bitCast(l);
        const ri: i64 = @bitCast(r);
        const raw: Reg = switch (tag) {
            .bit_and => l & r,
            .bit_or => l | r,
            .bit_xor => l ^ r,
            .shl => @bitCast(li << @as(u6, @intCast(@min(ri, 63)))),
            .shr => if (layout != null and !layout.?.signed)
                l >> @as(u6, @intCast(@min(r, 63)))
            else
                @bitCast(li >> @as(u6, @intCast(@min(ri, 63)))),
            else => unreachable,
        };
        return if (layout) |integer| integer.normalize(raw) else raw;
    }

    fn cmp(self: *Vm, tag: OpTag, lty: TypeId, l: Reg, r: Reg) Error!bool {
        if (lty == .type_value and (tag == .cmp_eq or tag == .cmp_ne)) {
            const equal = (try self.requireTable()).sameType(TypeId.fromIndex(try self.typeIdxOf(l)), TypeId.fromIndex(try self.typeIdxOf(r)));
            return if (tag == .cmp_eq) equal else !equal;
        }
        if (isFloat(lty)) {
            const lf: f64 = @bitCast(l);
            const rf: f64 = @bitCast(r);
            return switch (tag) {
                .cmp_eq => lf == rf,
                .cmp_ne => lf != rf,
                .cmp_lt => lf < rf,
                .cmp_le => lf <= rf,
                .cmp_gt => lf > rf,
                .cmp_ge => lf >= rf,
                else => unreachable,
            };
        }
        if (lty == .bool) {
            const lb = l != 0;
            const rb = r != 0;
            return switch (tag) {
                .cmp_eq => lb == rb,
                .cmp_ne => lb != rb,
                else => {
                    self.detail = "comptime VM: bool comparison supports only == / !=";
                    return error.TypeError;
                },
            };
        }
        const layout = (try self.requireTable()).integerLayout(lty);
        if (layout != null and !layout.?.signed) return switch (tag) {
            .cmp_eq => l == r,
            .cmp_ne => l != r,
            .cmp_lt => l < r,
            .cmp_le => l <= r,
            .cmp_gt => l > r,
            .cmp_ge => l >= r,
            else => unreachable,
        };
        const li: i64 = @bitCast(l);
        const ri: i64 = @bitCast(r);
        return switch (tag) {
            .cmp_eq => li == ri,
            .cmp_ne => li != ri,
            .cmp_lt => li < ri,
            .cmp_le => li <= ri,
            .cmp_gt => li > ri,
            .cmp_ge => li >= ri,
            else => unreachable,
        };
    }

    fn requireTable(self: *Vm) Error!*const types.TypeTable {
        return self.table orelse {
            self.detail = "comptime VM: typed operation needs a type table (not provided)";
            return error.Unsupported;
        };
    }

    fn failMsg(self: *Vm, msg: []const u8) error{Unsupported} {
        self.detail = msg;
        return error.Unsupported;
    }

    fn failMissingOp(self: *Vm, name: []const u8) error{Unsupported} {
        const msg = std.fmt.bufPrint(&missing_op_buf, "the compile-time evaluator has no implementation of '{s}'", .{name}) catch
            "the compile-time evaluator has no implementation of this operation";
        return self.failMsg(msg);
    }

    /// Like `failMsg` but for a runtime-formatted reason (e.g. naming the offending
    /// variant). Allocated in `gpa` so it survives to the host's diagnostic render;
    /// the build fails on this path, so the small leak is moot.
    fn failFmt(self: *Vm, comptime fmt: []const u8, args: anytype) error{Unsupported} {
        self.detail = std.fmt.allocPrint(self.gpa, fmt, args) catch "comptime VM: out of memory formatting diagnostic";
        return error.Unsupported;
    }

    fn badRef(self: *Vm) error{Unsupported} {
        self.detail = "comptime VM: malformed IR — operand ref out of range (unresolved name?)";
        return error.Unsupported;
    }

    /// The IR type of operand `r`, bounds-checked. Lowering-time IR can carry an
    /// out-of-range / `Ref.none` operand (an unresolved name lowers to a dangling
    /// ref); reading `ref_types` raw would panic, so bail instead. The companion
    /// to `Frame.get`'s `bad_ref` guard (which covers the value side; this covers
    /// the type side).
    fn refTy(self: *Vm, ref_types: []const TypeId, r: Ref) Error!TypeId {
        if (r.index() >= ref_types.len) return self.badRef();
        return ref_types[r.index()];
    }

    /// Dispatch a call to function `fid` with `args` (Refs in the current frame),
    /// shared by `call` (static callee) and `call_indirect` (func-ref callee). An
    /// extern/bodyless callee routes to the native libc memory builtins (else
    /// bails); a normal callee runs on the VM. Aggregate args pass as their Addr
    /// over the shared comptime memory (no copy).
    fn invoke(self: *Vm, fid: inst_mod.FuncId, args: []const Ref, frame: *Frame, ref: usize, ref_types: []const TypeId, result_ty: TypeId) Error!Reg {
        const module = self.module orelse return self.failMsg("comptime VM: call needs a module (not provided)");
        if (fid.index() >= module.functions.items.len) return self.failMsg("comptime VM: call to an out-of-range function id");
        const callee = module.getFunction(fid);
        if (std.mem.eql(u8, module.types.getString(callee.name), "@panic")) return self.comptimePanic(callee, args, frame);
        const argbuf = self.gpa.alloc(Reg, args.len) catch @panic("comptime VM: out of memory (call args)");
        defer self.gpa.free(argbuf);
        for (args, 0..) |a, i| argbuf[i] = frame.get(a.index());
        if (callee.is_extern or callee.blocks.items.len == 0) {
            const name = module.types.getString(callee.name);
            // A curated set of libc MEMORY builtins is modeled natively on comptime
            // memory (sandboxed, target-aware) — comptime malloc/free/memcpy/…
            // never reach the host heap or dlsym.
            if (try self.callMemBuiltin(name, args, frame, ref_types)) |r| return r;
            // An `evaluate`-mode intrinsic: the comptime compiler-API, serviced
            // natively on comptime memory. The REGISTRY is the safety boundary —
            // dispatch only for an entry whose mode says the VM owns it, under
            // the entry's registered name. A `lower`/`dual` intrinsic reaching here would
            // be a lowering bug, so it falls through to the extern path and fails
            // loudly rather than being serviced by the wrong handler.
            if (callee.intrinsic) |id| {
                const entry = intrinsics.byId(id);
                if (entry.mode == .evaluate) {
                    if (try self.callCompilerFn(id, entry.name, args, frame, ref_types, result_ty)) |r| return r;
                }
            }
            // General host-FFI escape: any other extern resolves via dlsym and is
            // dispatched through the host_ffi trampolines. Because `Addr` is a real
            // host pointer, args pass as `usize` untouched (a scalar's bits OR a
            // pointer) and a pointer return comes back as a valid `Addr` — no
            // translation. Aggregate/float args+returns aren't marshaled yet (4D.2).
            @constCast(module).comptime_host_effects = true;
            return self.callHostExtern(callee, name, args, frame, ref_types);
        }
        self.call_stack.append(self.gpa, fid) catch @panic("comptime VM: out of memory (call stack)");
        defer _ = self.call_stack.pop();
        const result = try self.runInto(callee, argbuf, try self.retSlot(frame, ref, result_ty));
        if (callee.comptime_role == .run_wrapper) try self.checkRunEscape(module, callee.ret, callee.comptime_display_name orelse callee.name, result);
        return result;
    }

    /// A `@panic` the VM reaches writes `file:line: msg` to stderr, and the
    /// compiler exits with code 1. A site with no line writes `msg` alone.
    /// Under captured output the text is captured, and the evaluation fails.
    fn comptimePanic(self: *Vm, callee: *const Function, args: []const Ref, frame: *Frame) Error!Reg {
        const table = try self.requireTable();
        const base: usize = if (callee.has_implicit_ctx) 1 else 0;
        if (args.len < base + 2 or callee.params.len < base + 2) return self.failMsg("comptime @panic: missing arguments");
        const msg = try self.readStringArg(table, frame.get(args[base].index()));
        const site_ty = callee.params[base + 1].ty;
        const site = frame.get(args[base + 1].index());
        const file = try self.readStringArg(table, site + fieldOffset(table, site_ty, 0));
        const line: i32 = @bitCast(@as(u32, @truncate(try self.machine.readWord(site + fieldOffset(table, site_ty, 2), 4))));
        const text = if (line != 0)
            std.fmt.allocPrint(self.gpa, "{s}:{d}: {s}\n", .{ file, line, msg }) catch @panic("comptime VM: out of memory (panic text)")
        else
            std.fmt.allocPrint(self.gpa, "{s}\n", .{msg}) catch @panic("comptime VM: out of memory (panic text)");
        defer self.gpa.free(text);
        if (self.capture_output) |cap| {
            cap.appendSlice(self.gpa, text) catch {};
            return self.failMsg("comptime test panicked");
        }
        _ = std.c.write(2, text.ptr, text.len);
        std.c.exit(1);
    }

    /// The slot a call at `ref` receives its `ty` result in when that is an aggregate.
    fn retSlot(self: *Vm, frame: *Frame, ref: usize, ty: TypeId) Error!?Addr {
        const table = try self.requireTable();
        if (kindOf(table, ty) != .aggregate) return null;
        return self.slotFor(table, frame, ref, ty);
    }

    /// Fail the evaluation when a failable `@run` wrapper returns an error,
    /// which no `@run` lets escape.
    fn checkRunEscape(self: *Vm, module: *const Module, ret: TypeId, name: types.StringId, result: Reg) Error!void {
        if (ret.isBuiltin()) return;
        const table = try self.requireTable();
        const tag = switch (table.get(ret)) {
            .@"error" => try self.memberWord(table, ret, result),
            .failable => |f| try self.memberWord(table, f.err, try self.readField(table, result + fieldOffset(table, ret, @intCast(table.failableValueSlotCount(f))), f.err)),
            else => return,
        };
        if (tag == 0) return;
        return self.failFmt("`@run` ({s}) raised an unhandled error: {s}", .{ module.types.getString(name), module.types.tags.getName(@intCast(tag)) });
    }

    /// The value of a `@run` wrapper's `result` of type `ret`: a failable
    /// result's success value, failing the evaluation on an escaping error.
    fn runSuccess(self: *Vm, module: *const Module, ret: TypeId, name: types.StringId, result: Reg) Error!Reg {
        try self.checkRunEscape(module, ret, name, result);
        if (ret.isBuiltin()) return result;
        const table = try self.requireTable();
        const f = switch (table.get(ret)) {
            .@"error" => return 0,
            .failable => |f| f,
            else => return result,
        };
        const n = table.failableValueSlotCount(f);
        if (n == 0) return 0;
        if (n == 1) return self.readField(table, result + fieldOffset(table, ret, 0), f.value);
        const addr = self.machine.allocBytes(table.typeSizeBytes(f.value), table.typeAlignBytes(f.value));
        for (0..n) |i| {
            const slot = table.failableValueSlotType(f, i);
            try self.writeField(table, addr + fieldOffset(table, f.value, @intCast(i)), slot, try self.readField(table, result + fieldOffset(table, ret, @intCast(i)), slot));
        }
        return addr;
    }

    /// The measurement of a type an open set's layout decides, or null while it
    /// can still change. After the freeze the type table holds the final layout;
    /// before it, only a measurement published as settled is readable.
    fn settledSetLayout(module: *const Module, q: inst_mod.SetLayoutOf) ?i64 {
        if (module.open_sets_final) return switch (q.query) {
            .size => @intCast(module.types.typeSizeBytes(q.measured)),
            .alignment => @intCast(module.types.typeAlignBytes(q.measured)),
        };
        const settled = module.open_set_layouts.get(q.measured) orelse return null;
        return switch (q.query) {
            .size => settled.size,
            .alignment => settled.alignment,
        };
    }

    /// Park this evaluation until `request` is answered. The park suspends the
    /// task, so every interpreter frame below this call survives untouched and
    /// the resume lands right here — the awaiting instruction runs on, it never
    /// runs again. Outside a task (a direct `run`), or with no scheduler to ask,
    /// the answer is `.unavailable` and nothing suspends.
    fn awaitFact(self: *Vm, request: FactRequest) FactResolution {
        if (self.fact_scheduler == null) return .unavailable;
        const task = comptime_async.current() orelse return .unavailable;
        self.parked_task = task;
        self.pending_fact = request;
        comptime_async.park();
        return self.fact_resolution;
    }

    /// Hand `resolution` to the parked evaluation and run it on, from the driver
    /// side. Returns once the evaluation parks again or finishes.
    fn deliverFact(self: *Vm, resolution: FactResolution) void {
        const task = self.parked_task.?;
        self.fact_resolution = resolution;
        self.pending_fact = null;
        self.parked_task = null;
        comptime_async.unpark(task);
    }

    /// Call a real extern (libc / host) function via dlsym + the `host_ffi`
    /// trampolines — the comptime VM's host-FFI escape. Marshalling is trivial
    /// here because `Addr` is already a host
    /// pointer: every WORD-kind arg (scalar OR pointer) passes as `usize` verbatim,
    /// and a pointer return is a valid `Addr`. Non-word (aggregate/string/float)
    /// args+returns bail loudly (4D.2 adds them) — never a silent miscall.
    fn callHostExtern(self: *Vm, callee: *const Function, name: []const u8, args: []const Ref, frame: *Frame, ref_types: []const TypeId) Error!Reg {
        const table = try self.requireTable();
        if (args.len > 8) return self.failMsg("comptime extern call: more than 8 args (host_ffi trampolines max out at 8)");
        const symbol = (host_ffi.lookupSymbol(self.gpa, name) catch return self.failMsg("comptime extern call: dlsym error looking up symbol")) orelse
            return self.failMsg("comptime extern call: symbol not found via dlsym (target-specific binding called at compile time?)");

        var packed_args: [8]usize = undefined;
        for (args, 0..) |a, i| {
            packed_args[i] = try self.marshalExternArg(table, try self.refTy(ref_types, a), frame.get(a.index()));
        }
        const argv = packed_args[0..args.len];
        const fixed = callee.params.len;
        const variadic = callee.is_c_variadic and args.len > fixed;
        const ret = callee.ret;

        if (isFloat(ret))
            return self.failMsg("comptime extern call: float return not supported (host_ffi has no float trampoline)");
        if (ret == .void or ret == .noreturn) {
            if (variadic)
                host_ffi.callVoidRetVar(symbol, fixed, argv) catch return self.failMsg("comptime extern call failed (void)")
            else
                host_ffi.callVoidRet(symbol, argv) catch return self.failMsg("comptime extern call failed (void)");
            return @as(Reg, 0);
        }
        // The C function returns a single register word. For a plain word return
        // that word IS the result. For an OPTIONAL whose child is itself a single
        // word (e.g. `-> ?i32`), the C returns the bare payload and we wrap it into
        // the `{payload@0, has@sizeof(child)}` aggregate below (present iff
        // non-null) — mirroring emit_llvm's wrapping of such an extern return.
        const opt_child: ?TypeId = if (!ret.isBuiltin() and table.get(ret) == .optional) blk: {
            const ch = table.get(ret).optional.child;
            // An optional with a SENTINEL (pointer) child is itself a word and is
            // handled by the plain-word path; only the `{payload, has}` aggregate
            // form (kindOf == .aggregate) needs wrapping here.
            break :blk if (kindOf(table, ret) == .aggregate and kindOf(table, ch) == .word and !isFloat(ch)) ch else null;
        } else null;
        const word_ty: TypeId = opt_child orelse ret;
        if (kindOf(table, word_ty) != .word or isFloat(word_ty))
            return self.failFmt("comptime extern call '{s}': non-word (aggregate/string/float) return ({s}) not yet supported on the VM", .{ name, table.typeName(ret) });
        // A pointer-ish return goes through callPtrRet (void* ABI); an integer-ish
        // return through callIntRet (i64 ABI). Either way the result is a single
        // word — a returned pointer is already a valid absolute `Addr`.
        const r: u64 = if (isPointerish(table, word_ty)) blk: {
            break :blk if (variadic)
                host_ffi.callPtrRetVar(symbol, fixed, argv) catch return self.failMsg("comptime extern call failed (ptr)")
            else
                host_ffi.callPtrRet(symbol, argv) catch return self.failMsg("comptime extern call failed (ptr)");
        } else blk: {
            const v = if (variadic)
                host_ffi.callIntRetVar(symbol, fixed, argv) catch return self.failMsg("comptime extern call failed (int)")
            else
                host_ffi.callIntRet(symbol, argv) catch return self.failMsg("comptime extern call failed (int)");
            break :blk @bitCast(v);
        };
        if (opt_child) |child| {
            // Wrap the bare payload word into the `{payload, has}` optional aggregate.
            const addr = self.machine.allocBytes(table.typeSizeBytes(ret), table.typeAlignBytes(ret));
            try self.writeField(table, addr, child, r);
            try self.machine.writeWord(addr + table.typeSizeBytes(child), 1, @intFromBool(r != 0));
            return @as(Reg, addr);
        }
        return normalizeWord(table, word_ty, r);
    }

    /// Marshal one extern arg (of IR type `aty`, register value `reg`) to the `usize`
    /// the host_ffi trampolines expect. A scalar/pointer WORD passes verbatim (a
    /// pointer Reg is already a host pointer). A string/slice fat-pointer is copied
    /// into a NUL-terminated buffer and its `char*` passed. Floats (no float
    /// trampoline) and non-fat-pointer
    /// aggregates bail loudly — never a silent miscall.
    fn marshalExternArg(self: *Vm, table: *const types.TypeTable, aty: TypeId, reg: Reg) Error!usize {
        switch (kindOf(table, aty)) {
            .word => {
                if (isFloat(aty))
                    return self.failMsg("comptime extern call: float arg not supported (host_ffi has no float trampoline)");
                if (isPointerish(table, aty)) try self.touch(reg, 1, .read);
                return @intCast(reg); // scalar bits OR host pointer
            },
            .aggregate => {
                // Only a string/slice `{ptr, len}` fat pointer marshals (→ a
                // NUL-terminated `char*`); any other aggregate bails.
                switch (table.get(aty)) {
                    .slice => {},
                    else => return self.failMsg("comptime extern call: non-string/slice aggregate arg not marshaled on the VM"),
                }
                const n: usize = @intCast(try self.sliceLen(table, aty, reg));
                const data = try self.sliceData(table, reg);
                try self.touch(data, n, .read);
                const buf = self.machine.allocBytes(n + 1, 1); // zeroed → NUL at [n]
                if (n > 0) @memcpy(try self.machine.bytes(buf, n), try self.machine.bytes(data, n));
                return @intCast(buf);
            },
            .unsupported => return self.failMsg("comptime extern call: unsupported arg type"),
        }
    }

    /// Largest single comptime allocation the VM will service natively. A bogus /
    /// pathological comptime `malloc` above this bails rather than OOM-panicking
    /// the compiler via `allocBytes`.
    const max_builtin_alloc: usize = 1 << 28; // 256 MiB
    const align_cap_msg = "an '@align' above 268435456 exceeds the compile-time evaluator's cap";

    /// The `len` operand of a byte-memory intrinsic, read at its own integer
    /// type. A negative signed length is a comptime error.
    fn memBuiltinLength(self: *Vm, len: Ref, frame: *Frame, ref_types: []const TypeId) Error!usize {
        const table = try self.requireTable();
        const layout = table.integerLayout(try self.refTy(ref_types, len)) orelse
            return self.failMsg("comptime byte-memory intrinsic: the length is not an integer");
        const word = layout.normalize(frame.get(len.index()));
        if (layout.signed and @as(i64, @bitCast(word)) < 0)
            return self.failMsg("comptime byte-memory intrinsic: the length is negative");
        return std.math.cast(usize, word) orelse self.failMsg("comptime byte-memory intrinsic: the length is too large");
    }

    /// `addr`, when the `len` bytes at it end inside the address space.
    fn memBuiltinRange(self: *Vm, addr: Addr, len: usize) Error!Addr {
        _ = std.math.add(Addr, addr, len) catch
            return self.failMsg("comptime byte-memory intrinsic: the bytes run past the end of the address space");
        return addr;
    }

    /// Read call arg `i` as a non-negative byte count (libc size/length arg).
    fn argLen(self: *Vm, args: []const Ref, frame: *Frame, i: usize) Error!usize {
        const w: i64 = @bitCast(frame.get(args[i].index()));
        return std.math.cast(usize, w) orelse self.failMsg("comptime mem builtin: negative/oversized size arg");
    }

    /// Model a curated set of libc MEMORY builtins directly on comptime memory, so a
    /// comptime `malloc`/`free`/`memcpy`/… stays sandboxed (no host heap, no
    /// dlsym) and target-aware. Returns the result word, or `null` if `name` is
    /// not one of them (the caller then bails). libc `malloc` returns
    /// 16-byte-aligned storage; we match that. Only the backing memory differs
    /// from a real libc call (comptime arena vs host heap), which the result can't see.
    fn callMemBuiltin(self: *Vm, name: []const u8, args: []const Ref, frame: *Frame, ref_types: []const TypeId) Error!?Reg {
        // Error return-trace runtime (sx_trace.c, linked into the compiler). A
        // comptime failable that raises emits `sx_trace_push(trace_frame())` as it
        // unwinds; service it natively so the trace buffer the host reads is
        // populated.
        if (std.mem.eql(u8, name, "sx_trace_push")) {
            if (args.len >= 1) sx_trace_push(frame.get(args[0].index()));
            return @as(Reg, 0);
        }
        if (std.mem.eql(u8, name, "sx_trace_clear")) {
            sx_trace_clear();
            return @as(Reg, 0);
        }
        if (std.mem.eql(u8, name, "sx_trace_len")) {
            return @as(Reg, sx_trace_len());
        }
        if (std.mem.eql(u8, name, "sx_trace_truncated")) {
            return @as(Reg, sx_trace_truncated());
        }
        if (std.mem.eql(u8, name, "sx_trace_frame_at")) {
            const idx: u32 = if (args.len >= 1) @truncate(frame.get(args[0].index())) else 0;
            return @as(Reg, sx_trace_frame_at(idx));
        }
        if (std.mem.eql(u8, name, "sx_trace_swap")) {
            const addr = if (args.len >= 1) frame.get(args[0].index()) else null_addr;
            const ring: *SxTraceRing = if (addr == null_addr)
                self.own_trace_ring orelse return self.failMsg("comptime sx_trace_swap: no active evaluation trace ring")
            else blk: {
                if (addr % @alignOf(SxTraceRing) != 0) return self.failMsg("comptime sx_trace_swap: ring pointer is misaligned");
                try self.touch(addr, @sizeOf(SxTraceRing), .write);
                break :blk @ptrFromInt(@as(usize, @intCast(addr)));
            };
            const prev = sx_trace_swap(ring);
            return if (prev) |p| @intCast(@intFromPtr(p)) else null_addr;
        }
        if (self.capture_output) |cap| {
            if (std.mem.eql(u8, name, "write") and args.len >= 3) {
                const fd: i32 = @truncate(@as(i64, @bitCast(frame.get(args[0].index()))));
                if (fd == 1 or fd == 2) {
                    const ptr = frame.get(args[1].index());
                    const n = try self.argLen(args, frame, 2);
                    if (n > 0) {
                        try self.touch(ptr, n, .read);
                        const slice = try self.machine.bytes(ptr, n);
                        cap.appendSlice(self.gpa, slice) catch {};
                    }
                    return @as(Reg, @intCast(n));
                }
            }
            if (std.mem.eql(u8, name, "_exit") or std.mem.eql(u8, name, "exit") or std.mem.eql(u8, name, "abort")) {
                return self.failMsg("comptime test panicked");
            }
        }
        if (std.mem.eql(u8, name, "malloc")) {
            if (args.len < 1) return self.failMsg("comptime malloc: missing size arg");
            const size = try self.argLen(args, frame, 0);
            if (size > max_builtin_alloc) return self.failMsg("comptime malloc: size exceeds the VM cap");
            return self.machine.allocBytes(size, 16);
        }
        if (std.mem.eql(u8, name, "calloc")) {
            if (args.len < 2) return self.failMsg("comptime calloc: missing args");
            const n = try self.argLen(args, frame, 0);
            const sz = try self.argLen(args, frame, 1);
            const total = std.math.mul(usize, n, sz) catch return self.failMsg("comptime calloc: size overflow");
            if (total > max_builtin_alloc) return self.failMsg("comptime calloc: size exceeds the VM cap");
            return self.machine.allocBytes(total, 16); // allocBytes zero-inits
        }
        if (std.mem.eql(u8, name, "free")) {
            // No per-object free: comptime allocations live to `Vm.deinit`.
            return @as(Reg, 0);
        }
        if (std.mem.eql(u8, name, "memcpy") or std.mem.eql(u8, name, "memmove")) {
            if (args.len < 3) return self.failMsg("comptime memcpy: missing args");
            const dst = frame.get(args[0].index());
            const src = frame.get(args[1].index());
            const n = try self.argLen(args, frame, 2);
            if (n > 0) {
                try self.touch(src, n, .read);
                try self.touch(dst, n, .write);
                const d = try self.machine.bytes(dst, n);
                const s = try self.machine.bytes(src, n);
                // Overlap-safe (memmove semantics; correct for memcpy's too).
                if (dst < src) std.mem.copyForwards(u8, d, s) else std.mem.copyBackwards(u8, d, s);
            }
            return dst; // libc returns dst
        }
        if (std.mem.eql(u8, name, "memset")) {
            if (args.len < 3) return self.failMsg("comptime memset: missing args");
            const dst = frame.get(args[0].index());
            const byte: u8 = @truncate(frame.get(args[1].index()));
            const n = try self.argLen(args, frame, 2);
            if (n > 0) {
                try self.touch(dst, n, .write);
                @memset(try self.machine.bytes(dst, n), byte);
            }
            return dst; // libc returns dst
        }
        if (std.mem.eql(u8, name, "memcmp")) {
            if (args.len < 3) return self.failMsg("comptime memcmp: missing args");
            const a = frame.get(args[0].index());
            const b = frame.get(args[1].index());
            const n = try self.argLen(args, frame, 2);
            if (n > 0) {
                try self.touch(a, n, .read);
                try self.touch(b, n, .read);
                const ab = try self.machine.bytes(a, n);
                const bb = try self.machine.bytes(b, n);
                for (ab, bb) |x, y| {
                    if (x != y) {
                        const diff: i64 = @as(i64, x) - @as(i64, y);
                        return @bitCast(diff);
                    }
                }
            }
            return @as(Reg, 0);
        }
        if (std.mem.eql(u8, name, "pthread_key_create")) {
            if (args.len < 2) return self.failMsg("comptime pthread_key_create: missing args");
            const table = try self.requireTable();
            const key_ptr = frame.get(args[0].index());
            const ptr_ty = try self.refTy(ref_types, args[0]);
            const key_size: usize = if (!ptr_ty.isBuiltin() and table.get(ptr_ty) == .pointer)
                table.typeSizeBytes(table.get(ptr_ty).pointer.pointee)
            else
                @sizeOf(usize);
            if (key_size == 0 or key_size > 8) return self.failMsg("comptime pthread_key_create: invalid key pointer type");
            try self.touch(key_ptr, key_size, .write);
            const key = self.next_pthread_key;
            self.next_pthread_key += 1;
            self.pthread_keys.put(self.gpa, key, null_addr) catch @panic("comptime VM: out of memory (pthread key)");
            try self.machine.writeWord(key_ptr, key_size, key);
            return @as(Reg, 0);
        }
        if (std.mem.eql(u8, name, "pthread_key_delete")) {
            if (args.len < 1) return self.failMsg("comptime pthread_key_delete: missing key arg");
            const key = frame.get(args[0].index());
            return if (self.pthread_keys.remove(key)) @as(Reg, 0) else @as(Reg, @intFromEnum(std.c.E.INVAL));
        }
        if (std.mem.eql(u8, name, "pthread_getspecific")) {
            if (args.len < 1) return self.failMsg("comptime pthread_getspecific: missing key arg");
            const key = frame.get(args[0].index());
            return self.pthread_keys.get(key) orelse null_addr;
        }
        if (std.mem.eql(u8, name, "pthread_setspecific")) {
            if (args.len < 2) return self.failMsg("comptime pthread_setspecific: missing args");
            const key = frame.get(args[0].index());
            const val = frame.get(args[1].index());
            const slot = self.pthread_keys.getPtr(key) orelse return @as(Reg, @intFromEnum(std.c.E.INVAL));
            slot.* = val;
            return @as(Reg, 0);
        }
        return null; // not a modeled builtin → caller bails
    }

    /// Service a welded `compiler`-library function natively on comptime memory — the
    /// comptime compiler-API. Returns the result
    /// word, or `null` for an unknown name (caller bails). Reads/writes comptime
    /// memory directly instead of marshaling `Value`s. The seed pair is the
    /// string-pool round-trip:
    ///   `intern(s: string) -> StringId` and `text_of(id: StringId) -> string`.
    /// Read compiler-call arg `i` as a u32 handle (a `StringId` / `TypeId` word),
    /// range-checked — never a silent truncation.
    fn argHandle(self: *Vm, args: []const Ref, frame: *Frame, i: usize) Error!u32 {
        const raw = frame.get(args[i].index());
        if (raw > std.math.maxInt(u32)) return self.failMsg("comptime compiler call: handle arg out of u32 range");
        return @intCast(raw);
    }

    /// Read compiler-call arg `i` as a `TypeId` handle.
    fn argTypeId(self: *Vm, args: []const Ref, frame: *Frame, i: usize) Error!TypeId {
        return @enumFromInt(try self.argHandle(args, frame, i));
    }

    /// Service a `@comptime.fs` intrinsic on the file system of the machine
    /// that runs the compiler (`comptime_fs`). Null for any other intrinsic.
    fn callComptimeFs(self: *Vm, table: *const types.TypeTable, intr: intrinsics.Id, args: []const Ref, frame: *Frame, result_ty: TypeId) Error!?Reg {
        if (!std.mem.eql(u8, intrinsics.byId(intr).module, intrinsics.comptime_fs)) return null;
        const module = self.module orelse return self.failMsg("comptime fs: call needs a module (not provided)");
        @constCast(module).comptime_host_effects = true;
        const fs = comptime_fs;
        const w = struct {
            fn int(f: *Frame, a: []const Ref, i: usize) i64 {
                return @bitCast(f.get(a[i].index()));
            }
        };
        switch (intr) {
            .@"@comptime.fs.open" => {
                const path = try self.fsPath(table, args, frame, 0);
                defer self.gpa.free(path);
                return try self.fsResult(i64, table, result_ty, fs.open(path, @truncate(w.int(frame, args, 1))));
            },
            .@"@comptime.fs.close" => return try self.fsResult(void, table, result_ty, fs.close(w.int(frame, args, 0))),
            .@"@comptime.fs.read" => return try self.fsResult(i64, table, result_ty, fs.read(w.int(frame, args, 0), try self.fsBytes(table, args, frame, 1, .write))),
            .@"@comptime.fs.write" => return try self.fsResult(i64, table, result_ty, fs.write(w.int(frame, args, 0), try self.fsBytes(table, args, frame, 1, .read))),
            .@"@comptime.fs.seek" => return try self.fsResult(i64, table, result_ty, fs.seek(w.int(frame, args, 0), w.int(frame, args, 1), @truncate(w.int(frame, args, 2)))),
            .@"@comptime.fs.setLength" => return try self.fsResult(void, table, result_ty, fs.setLength(w.int(frame, args, 0), w.int(frame, args, 1))),
            .@"@comptime.fs.modifiedSeconds" => return try self.fsResult(i64, table, result_ty, fs.modifiedSeconds(w.int(frame, args, 0))),
            .@"@comptime.fs.access", .@"@comptime.fs.deleteFile", .@"@comptime.fs.deleteDir", .@"@comptime.fs.openDir" => {
                const path = try self.fsPath(table, args, frame, 0);
                defer self.gpa.free(path);
                return switch (intr) {
                    .@"@comptime.fs.access" => try self.fsResult(void, table, result_ty, fs.access(path)),
                    .@"@comptime.fs.deleteFile" => try self.fsResult(void, table, result_ty, fs.deleteFile(path)),
                    .@"@comptime.fs.deleteDir" => try self.fsResult(void, table, result_ty, fs.deleteDir(path)),
                    else => try self.fsResult(i64, table, result_ty, fs.openDir(path)),
                };
            },
            .@"@comptime.fs.createDir", .@"@comptime.fs.setMode", .@"@comptime.fs.setModifiedSeconds" => {
                const path = try self.fsPath(table, args, frame, 0);
                defer self.gpa.free(path);
                const v = w.int(frame, args, 1);
                return switch (intr) {
                    .@"@comptime.fs.createDir" => try self.fsResult(void, table, result_ty, fs.createDir(path, @truncate(@as(u64, @bitCast(v))))),
                    .@"@comptime.fs.setMode" => try self.fsResult(void, table, result_ty, fs.setMode(path, @truncate(@as(u64, @bitCast(v))))),
                    else => try self.fsResult(void, table, result_ty, fs.setModifiedSeconds(path, v)),
                };
            },
            .@"@comptime.fs.rename", .@"@comptime.fs.symLink" => {
                const first = try self.fsPath(table, args, frame, 0);
                defer self.gpa.free(first);
                const second = try self.fsPath(table, args, frame, 1);
                defer self.gpa.free(second);
                if (intr == .@"@comptime.fs.rename") return try self.fsResult(void, table, result_ty, fs.rename(first, second));
                return try self.fsResult(void, table, result_ty, fs.symLink(first, second));
            },
            .@"@comptime.fs.realPath", .@"@comptime.fs.readLink" => {
                const path = try self.fsPath(table, args, frame, 0);
                defer self.gpa.free(path);
                const out = try self.fsBytes(table, args, frame, 1, .write);
                const r = if (intr == .@"@comptime.fs.realPath") fs.realPath(path, out) else fs.readLink(path, out);
                return try self.fsResult(i64, table, result_ty, switch (r) {
                    .ok => |n| .{ .ok = @intCast(n) },
                    .failed => |f| .{ .failed = f },
                });
            },
            .@"@comptime.fs.readDir" => {
                const out_reg = frame.get(args[1].index());
                const out = try self.fsBytes(table, args, frame, 1, .write);
                return try self.fsResult(?Reg, table, result_ty, switch (fs.readDir(w.int(frame, args, 0), out)) {
                    .ok => |n| .{ .ok = if (n) |len| try self.makeSlice(table, .string, try self.sliceData(table, out_reg), len) else null },
                    .failed => |f| .{ .failed = f },
                });
            },
            .@"@comptime.fs.closeDir" => return try self.fsResult(void, table, result_ty, fs.closeDir(w.int(frame, args, 0))),
            else => return null,
        }
    }

    /// String arg `i` of a `@comptime.fs` call as a NUL-terminated copy, owned
    /// by `gpa`.
    fn fsPath(self: *Vm, table: *const types.TypeTable, args: []const Ref, frame: *Frame, i: usize) Error![:0]u8 {
        const text = try self.fsBytes(table, args, frame, i, .read);
        return self.gpa.dupeZ(u8, text) catch @panic("comptime VM: out of memory (fs path)");
    }

    /// The bytes string arg `i` of a `@comptime.fs` call views.
    fn fsBytes(self: *Vm, table: *const types.TypeTable, args: []const Ref, frame: *Frame, i: usize, access: Access) Error![]u8 {
        const s = frame.get(args[i].index());
        const n: usize = @intCast(try self.sliceLen(table, .string, s));
        const data = try self.sliceData(table, s);
        try self.touch(data, n, access);
        return self.machine.bytes(data, n);
    }

    /// The `result_ty` value of a `@comptime.fs` call: `-> !E` or `-> (T, !E)`.
    /// A failure becomes the member of `E` its name names, else
    /// `E.Unexpected` carrying the host errno.
    fn fsResult(self: *Vm, comptime T: type, table: *const types.TypeTable, result_ty: TypeId, r: comptime_fs.Result(T)) Error!Reg {
        const err_ty: TypeId, const fallible = switch (table.get(result_ty)) {
            .@"error" => .{ result_ty, false },
            .failable => |f| .{ f.err, true },
            else => return self.failMsg("comptime fs: result type is not failable"),
        };
        const err: Reg = switch (r) {
            .ok => if (table.isPayloadCarryingChannel(err_ty)) try self.channelOf(table, err_ty, 0) else 0,
            .failed => |f| try self.fsError(table, err_ty, f),
        };
        if (!fallible) return err;
        const addr = self.machine.allocBytes(table.typeSizeBytes(result_ty), table.typeAlignBytes(result_ty));
        const f = table.get(result_ty).failable;
        const slots = table.failableValueSlotCount(f);
        try self.writeField(table, addr + fieldOffset(table, result_ty, @intCast(slots)), f.err, err);
        if (r == .failed or T == void) return addr;
        const slot_ty = table.failableValueSlotType(f, 0);
        const slot = addr + fieldOffset(table, result_ty, 0);
        switch (T) {
            i64 => try self.writeField(table, slot, slot_ty, @bitCast(r.ok)),
            ?Reg => if (r.ok) |v| {
                const child = table.get(slot_ty).optional.child;
                try self.writeField(table, slot, child, v);
                if (table.optionalShape(child) == .flag) try self.machine.writeWord(slot + table.typeSizeBytes(child), 1, 1);
            } else try self.writeOptionalNulls(table, slot_ty, slot),
            else => @compileError("comptime fs: no value slot for this type"),
        }
        return addr;
    }

    /// The `err_ty` value of failure `f`.
    fn fsError(self: *Vm, table: *const types.TypeTable, err_ty: TypeId, f: comptime_fs.Failure) Error!Reg {
        const members = table.get(err_ty).@"error".tags;
        var fallback: ?u32 = null;
        for (members) |m| {
            const name = table.getTagName(m);
            if (f.name) |n| {
                if (std.mem.eql(u8, name, n)) {
                    return if (table.isPayloadCarryingChannel(err_ty)) try self.channelOf(table, err_ty, m) else m;
                }
            }
            if (std.mem.eql(u8, name, "Unexpected")) fallback = m;
        }
        const unexpected = fallback orelse
            return self.failFmt("comptime fs: host errno {d} has no member in the error set", .{f.errno});
        const addr = try self.channelOf(table, err_ty, unexpected);
        try self.machine.writeWord(addr + member_bytes, 4, @as(u32, @bitCast(f.errno)));
        return addr;
    }

    /// Service an `evaluate`-mode intrinsic. Dispatch is keyed by the registry `id`;
    /// `name` is carried only for diagnostics. The caller has already checked the
    /// mode, so an id that is not evaluate-only cannot arrive here.
    fn callCompilerFn(self: *Vm, intr: intrinsics.Id, name: []const u8, args: []const Ref, frame: *Frame, ref_types: []const TypeId, result_ty: TypeId) Error!?Reg {
        const table = try self.requireTable();
        if (try self.callComptimeFs(table, intr, args, frame, result_ty)) |r| return r;
        if (intr == .@"@comptime.malloc") {
            const size: i64 = @bitCast(frame.get(args[0].index()));
            const alignment: i64 = @bitCast(frame.get(args[1].index()));
            if (size < 0 or alignment < 1 or !std.math.isPowerOfTwo(alignment)) return null_addr;
            if (@as(usize, @intCast(size)) > max_builtin_alloc or @as(usize, @intCast(alignment)) > max_builtin_alloc)
                return self.failMsg("comptime malloc: size exceeds the VM cap");
            return self.machine.allocBytes(@intCast(size), @intCast(alignment));
        }
        // A block lives until the evaluation ends.
        if (intr == .@"@comptime.free") return @as(Reg, 0);
        if (intr == .@"@rawIntern") {
            if (args.len != 1) return self.failMsg("comptime intern: expected one string arg");
            const s = frame.get(args[0].index()); // string fat-pointer Addr
            const text = try self.machine.bytes(try self.sliceData(table, s), @intCast(try self.sliceLen(table, .string, s)));
            // The string pool is genuinely mutable; the VM holds the table `const`
            // (it never mutates TYPE layout — interning a string is pool-only, so it
            // can't invalidate the cached type sizes the VM relies on).
            const id = @constCast(table).internString(text);
            return @as(Reg, @intFromEnum(id));
        }
        if (intr == .@"@rawTextOf") {
            if (args.len != 1) return self.failMsg("comptime text_of: expected one StringId arg");
            const raw = frame.get(args[0].index());
            if (raw > std.math.maxInt(u32)) return self.failMsg("comptime text_of: StringId out of range");
            const id: types.StringId = @enumFromInt(@as(u32, @intCast(raw)));
            return try self.makeStringValue(table, table.getString(id));
        }
        // ── read-only reflection readers ──────────────────────────
        // Type handle = a u32 `TypeId` (a word), exactly like `StringId` — so
        // these mirror intern/text_of's shape: word in, word out, no marshaling.
        if (intr == .@"@rawFindType") {
            if (args.len != 1) return self.failMsg("comptime find_type: expected one StringId arg");
            const sid: types.StringId = @enumFromInt(try self.argHandle(args, frame, 0));
            // Not found → the dedicated `unresolved` (0) sentinel, never a real
            // type id (mirrors `compiler_lib.handleFindType`).
            const tid = table.findByName(sid) orelse TypeId.unresolved;
            return @as(Reg, tid.index());
        }
        if (intr == .@"@rawFieldCount") {
            if (args.len != 1) return self.failMsg("comptime type_field_count: expected one TypeId arg");
            const tid = try self.argTypeId(args, frame, 0);
            // `TypeTable.memberCount`; a type with no member count bails loudly
            // (no silent 0).
            const count = table.memberCount(tid) orelse
                return self.failMsg("comptime type_field_count: type has no field/variant count");
            return @as(Reg, @bitCast(count));
        }
        if (intr == .@"@rawTypeName") {
            if (args.len != 1) return self.failMsg("comptime type_nominal_name: expected one TypeId arg");
            const tid = try self.argTypeId(args, frame, 0);
            const sid = table.nominalName(tid) orelse
                return self.failMsg("comptime type_nominal_name: type has no nominal name");
            return @as(Reg, @intFromEnum(sid));
        }
        if (intr == .@"@rawFieldName") {
            if (args.len != 2) return self.failMsg("comptime type_field_name: expected (TypeId, idx)");
            const tid = try self.argTypeId(args, frame, 0);
            const idx: i64 = @bitCast(frame.get(args[1].index()));
            const sid = table.memberName(tid, idx) orelse
                return self.failMsg("comptime type_field_name: out-of-range idx or unnamed member");
            return @as(Reg, @intFromEnum(sid));
        }
        if (intr == .@"@rawFieldType") {
            if (args.len != 2) return self.failMsg("comptime type_field_type: expected (TypeId, idx)");
            const tid = try self.argTypeId(args, frame, 0);
            const idx: i64 = @bitCast(frame.get(args[1].index()));
            const mty = table.memberType(tid, idx) orelse
                return self.failMsg("comptime type_field_type: out-of-range idx or member has no type");
            return @as(Reg, mty.index());
        }
        if (intr == .@"@rawTypeKind") {
            if (args.len != 1) return self.failMsg("comptime type_kind: expected one TypeId arg");
            const tid = try self.argTypeId(args, frame, 0);
            return @as(Reg, @bitCast(table.kindCode(tid))); // total — never bails
        }
        if (intr == .@"@rawVariantValue") {
            if (args.len != 2) return self.failMsg("comptime type_field_value: expected (TypeId, idx)");
            const tid = try self.argTypeId(args, frame, 0);
            const idx: i64 = @bitCast(frame.get(args[1].index()));
            const v = table.memberValue(tid, idx) orelse
                return self.failMsg("comptime type_field_value: non-enum or out-of-range idx");
            return @as(Reg, @bitCast(v));
        }
        // ── write side (lowering-time, mints into the type table) ───────────
        // These MINT into the type table via `@constCast(table)` — the same
        // mutable access the read-side `intern` uses (the table is genuinely
        // mutable; the VM merely holds it `const`). They take/return real `Type`
        // values (`.type_value` words = `TypeId.index()`).
        if (intr == .@"@rawDeclareType") {
            if (args.len != 1) return self.failMsg("comptime declare_type: expected (name)");
            const s = frame.get(args[0].index()); // string fat-pointer Addr
            const text = try self.machine.bytes(try self.sliceData(table, s), @intCast(try self.sliceLen(table, .string, s)));
            return @as(Reg, (self.declareNominal(table, text)).index());
        }
        if (intr == .@"@rawPointerTo") {
            if (args.len != 1) return self.failMsg("comptime pointer_to: expected (Type)");
            const t = try self.argTypeId(args, frame, 0);
            return @as(Reg, @constCast(table).intern(.{ .pointer = .{ .pointee = t } }).index());
        }
        if (intr == .@"@rawRegisterType") {
            return self.registerTypeVm(args, frame, ref_types);
        }
        // ── BuildOptions ───────────────────────────────────────────────────
        // `@buildOptions()` — the evaluation's `@BuildOptions` instance.
        if (intr == .@"@buildOptions") {
            return try self.buildOptionsAddr();
        }
        // `@onBuild(cb)` — register the build callback (`cb: (opt:
        // BuildOptions) -> bool`). The callback receives the `BuildOptions`
        // handle when invoked (the `post_link_takes_options` flag drives that).
        if (intr == .@"@onBuild") {
            if (args.len != 1) return self.failMsg("comptime onBuild: expected (cb)");
            const bc = self.build_config orelse
                return self.failMsg("comptime onBuild: no build config threaded into the VM");
            const fid = funcRefToId(frame.get(args[0].index())) orelse
                return self.failMsg("comptime onBuild: cb arg is not a function value");
            bc.post_link_callback_fn = fid;
            bc.post_link_takes_options = true;
            return @as(Reg, null_addr);
        }
        // ── build-pipeline metadata queries ─────────────────────
        // Read-only: the compiler answers them from the `BuildConfig` `main.zig`
        // forwards before the post-link callback runs. Each builds a fresh
        // `List(string)` in comptime memory (the result type drives its layout) — no
        // driver action, so they're pure data even in the sx-driven end state.
        if (intr == .@"@cObjectPaths") {
            if (args.len != 0) return self.failMsg("comptime cObjectPaths: expected no args");
            const bc = self.build_config orelse
                return self.failMsg("comptime cObjectPaths: no build config threaded into the VM");
            return try self.makeStringList(table, result_ty, bc.c_object_paths);
        }
        if (intr == .@"@linkLibraries") {
            if (args.len != 0) return self.failMsg("comptime linkLibraries: expected no args");
            const bc = self.build_config orelse
                return self.failMsg("comptime linkLibraries: no build config threaded into the VM");
            return try self.makeStringList(table, result_ty, bc.link_libraries);
        }
        // `@emitObject() -> string` — ACTION: verify + emit the codegen'd module
        // to its object file and return the path. Dispatches through the
        // host-installed hook (the VM can't emit itself); emission is sx-driven
        // via `defaultPipeline`.
        if (intr == .@"@emitObject") {
            if (args.len != 0) return self.failMsg("comptime emitObject: expected no args");
            const bc = self.build_config orelse
                return self.failMsg("comptime emitObject: no build config threaded into the VM");
            const hooks = bc.build_hooks orelse
                return self.failMsg("comptime emitObject: no build hooks installed (emit is a post-codegen-only action)");
            const path = hooks.emit_object(hooks.ctx) catch
                return self.failMsg("comptime emitObject: object emission failed");
            return try self.makeStringValue(table, path);
        }
        // The merged CLI + `@run` link flags the sx driver passes to `@link`.
        if (intr == .@"@buildFlags") {
            if (args.len != 0) return self.failMsg("comptime buildFlags: expected no args");
            const bc = self.build_config orelse return self.failMsg("comptime buildFlags: no build config");
            return try self.makeStringList(table, result_ty, bc.merged_link_flags);
        }
        // `@link(objects, output, libraries, frameworks, flags, target)` — the one
        // genuine ACTION: dispatch to the host-installed linker (the VM can't link
        // itself). Void return, because the build callback is not fallible; a
        // link failure bails loudly → hard build error. `ref_types` gives each
        // List(string) arg its concrete type for the comptime reader.
        if (intr == .@"@link") {
            if (args.len != 6) return self.failMsg("comptime link: expected (objects, output, libraries, frameworks, flags, target)");
            const bc = self.build_config orelse
                return self.failMsg("comptime link: no build config threaded into the VM");
            const hooks = bc.build_hooks orelse
                return self.failMsg("comptime link: no build hooks installed (link is a post-codegen-only action)");
            const objects = try self.readStringList(table, ref_types[args[0].index()], frame.get(args[0].index()));
            const output = try self.readStringArg(table, frame.get(args[1].index()));
            const libraries = try self.readStringList(table, ref_types[args[2].index()], frame.get(args[2].index()));
            const frameworks = try self.readStringList(table, ref_types[args[3].index()], frame.get(args[3].index()));
            const flags = try self.readStringList(table, ref_types[args[4].index()], frame.get(args[4].index()));
            const target_str = try self.readStringArg(table, frame.get(args[5].index()));
            hooks.link(hooks.ctx, objects, output, libraries, frameworks, flags, target_str) catch
                return self.failMsg("comptime link: linking failed");
            return @as(Reg, null_addr); // void
        }
        // The caller only routes here for a registry entry whose mode is
        // `evaluate`, so reaching this point means a registered intrinsic has no
        // VM handler. Returning null would drop it to the dlsym path, where it
        // would either fail as an undefined symbol or — worse — bind to an
        // unrelated host symbol of the same name. Name it and stop.
        return self.failMissingOp(name);
    }

    /// VM-native `register_type(handle: Type, kind: i64, members: []Member) -> Type`
    /// — fill a `declare_type`'d forward slot, branching on `kind` in the compiler
    /// (mirrors `compiler_lib.handleRegisterType`, but reads `[]Member` from comptime
    /// memory instead of decoding a `Value`). `Member` is `{ name: string, ty: Type }`.
    fn registerTypeVm(self: *Vm, args: []const Ref, frame: *Frame, ref_types: []const TypeId) Error!?Reg {
        const table = try self.requireTable();
        if (args.len != 3) return self.failMsg("comptime register_type: expected (handle, kind, members)");
        const handle = try self.argTypeId(args, frame, 0);
        const kind: i64 = @bitCast(frame.get(args[1].index()));

        // Decode the `[]Member` slice (element layout `{ name: string, ty: Type }`).
        const slice_ty = try self.refTy(ref_types, args[2]);
        const members_word = frame.get(args[2].index());
        var members = std.ArrayList(NamedMember).empty;
        defer members.deinit(self.gpa);
        try self.decodeMemberSlice(table, members_word, slice_ty, &members);
        // A comptime-constructed type with NO members is VALID for every kind
        // (empty struct / tuple / enum). The per-kind loops below
        // are vacuous for an empty member list and the dup-name checks stay
        // correct. The completion always sets `defined = true`, so the result is
        // distinguishable from a never-completed `declare(...)` placeholder
        // (which carries `defined = false`).

        const tbl = @constCast(table);
        if (self.hasDefinition(table, handle))
            return self.failFmt("comptime register_type: '{s}' already has a definition, and a type cannot be re-defined", .{table.formatTypeName(self.machine.arena.allocator(), handle, null)});
        const ident = nominalIdentOf(table.get(handle)).?;

        switch (kind) {
            2 => { // enum — members are variants, `ty` the payload (`void` for none)
                const variants = self.gpa.alloc(types.TypeInfo.EnumInfo.Variant, members.items.len) catch return self.failMsg("comptime register_type: out of memory");
                for (members.items, 0..) |m, i| {
                    for (variants[0..i]) |prev| if (prev.name == m.name) return self.failFmt("comptime register_type: duplicate variant name '{s}'", .{tbl.getString(m.name)});
                    variants[i] = .{ .name = m.name, .payload = m.ty };
                }
                tbl.replaceKeyedInfo(handle, .{ .@"enum" = .{ .name = ident.name, .variants = variants, .nominal_id = ident.nominal_id } });
            },
            1 => { // struct — `{ name, ty }` fields (dup names rejected)
                const flds = self.gpa.alloc(types.TypeInfo.StructInfo.Field, members.items.len) catch return self.failMsg("comptime register_type: out of memory");
                for (members.items, 0..) |m, i| {
                    for (flds[0..i]) |prev| if (prev.name == m.name) return self.failFmt("comptime register_type: duplicate member name '{s}'", .{tbl.getString(m.name)});
                    flds[i] = .{ .name = m.name, .ty = m.ty };
                }
                tbl.replaceKeyedInfo(handle, .{ .@"struct" = .{ .name = ident.name, .fields = flds, .nominal_id = ident.nominal_id } });
            },
            else => return self.failMsg("comptime register_type: unknown kind code"),
        }
        tbl.meta_defined.put(handle, {}) catch return self.failMsg("comptime register_type: out of memory");
        return @as(Reg, handle.index());
    }

    /// True unless `handle` is a slot nothing has defined yet — a `declare`
    /// placeholder or a forward-reference stub — under a name no source
    /// declaration claims. A declaration that registers later still defines
    /// the name, so it counts before its slot exists. Any other empty struct
    /// (a generic instance, a type function's result) is defined.
    fn hasDefinition(self: *const Vm, table: *const types.TypeTable, handle: TypeId) bool {
        if (table.meta_defined.contains(handle)) return true;
        const name = switch (table.get(handle)) {
            .@"enum" => |e| if (e.defined) return true else e.name,
            .@"struct" => |s| if (s.fields.len > 0 or !table.forward_stubs.contains(handle) or table.isDeclSlot(handle)) return true else s.name,
            else => return true,
        };
        const scheduler = self.fact_scheduler orelse return false;
        return scheduler.declares_type(scheduler.ctx, name);
    }

    /// Mint (or find) a forward `declare`'d nominal slot named `text`: an empty
    /// enum placeholder a later `define`/`register_type` completes in
    /// place. Idempotent — lowering already registered the named forward slot (so a
    /// `*Name` self-reference in the body resolved), so return THAT slot. Shared by
    /// the compiler-API `declare_type` and the metatype `declare` builtin.
    fn declareNominal(self: *Vm, table: *const types.TypeTable, text: []const u8) TypeId {
        _ = self;
        const tbl = @constCast(table);
        const name_id = tbl.internString(text);
        if (tbl.findByName(name_id)) |existing| return existing;
        return tbl.internNominal(.{ .@"enum" = .{ .name = name_id, .variants = &.{}, .defined = false } }, 0);
    }

    /// Decode a `[]{ name: string, ty: Type }` slice from comptime memory into interned
    /// `(StringId, TypeId)` pairs — the shared shape of a compiler-API `Member`, a
    /// metatype `EnumVariant { name, payload }`, and a `StructField { name, type }`.
    /// `slice_ty` (the slice's IR type) gives the element layout (field offsets +
    /// stride). Every malformed shape bails loudly (no silent default).
    fn decodeMemberSlice(self: *Vm, table: *const types.TypeTable, slice_word: Reg, slice_ty: TypeId, out: *std.ArrayList(NamedMember)) Error!void {
        if (slice_ty.isBuiltin() or table.get(slice_ty) != .slice)
            return self.failMsg("comptime define/register: members arg is not a slice");
        const member_ty = table.get(slice_ty).slice.element;
        if (member_ty.isBuiltin() or table.get(member_ty) != .@"struct" or table.get(member_ty).@"struct".fields.len != 2)
            return self.failMsg("comptime define/register: member element must be a {name, ty} struct");
        const mfields = table.get(member_ty).@"struct".fields;
        const name_off = fieldOffset(table, member_ty, 0);
        const ty_off = fieldOffset(table, member_ty, 1);
        const name_fty = mfields[0].ty; // string
        const len = try self.sliceLen(table, slice_ty, slice_word);
        const base = try self.sliceData(table, slice_word);
        const stride: Addr = @intCast(table.typeSizeBytes(member_ty));
        const tbl = @constCast(table);
        for (0..@intCast(len)) |i| {
            const elem = base + @as(Addr, @intCast(i)) * stride;
            const name_fp = try self.readField(table, elem + name_off, name_fty); // string fat-pointer Addr
            const mname = try self.machine.bytes(try self.sliceData(table, name_fp), @intCast(try self.sliceLen(table, name_fty, name_fp)));
            const mty: TypeId = @enumFromInt(@as(u32, @intCast(try self.readField(table, elem + ty_off, .type_value))));
            out.append(self.gpa, .{ .name = tbl.internString(mname), .ty = mty }) catch return self.failMsg("comptime define/register: out of memory");
        }
    }

    /// Resolve the `TypeId` a reflection builtin (`type_name` / `type_is_unsigned`)
    /// queries, given the arg's IR type `aty` and its register word `w`. A
    /// `.type_value` word IS a `TypeId`; an Any box `{ data@0, typeId@8 }` yields
    /// its typeId (the boxed value's runtime type), unless it == `type_value` — a
    /// boxed Type (the `@typeOf(x)` shape) whose real id sits behind the data
    /// pointer.
    fn reflectArgTypeId(self: *Vm, aty: TypeId, w: Reg) Error!TypeId {
        // A `TypeId` index is a u32; a word that doesn't fit is a garbage/mis-read
        // value (e.g. a wrong slice stride yielding an `Any` element at the wrong
        // offset — see 0522). Bail loudly instead of letting `@intCast` abort: the
        // VM must never crash.
        if (aty == .type_value) return TypeId.fromIndex(try self.typeIdxOf(w));
        if (aty == .any) {
            const tag = try self.machine.readWord(w + 8, 8);
            if (tag == @as(u64, TypeId.type_value.index())) {
                // A boxed Type: the data slot is the view's ADDRESS; the
                // TypeId sits behind it (an 8-byte load).
                const data = try self.machine.readWord(w, 8);
                return TypeId.fromIndex(try self.typeIdxOf(try self.machine.readWord(data, 8)));
            }
            return TypeId.fromIndex(try self.typeIdxOf(tag));
        }
        return self.failMsg("comptime reflection builtin: arg is not a Type value or an any box");
    }

    /// Narrow a 64-bit word to a `u32` `TypeId` index, bailing (never crashing) when
    /// it doesn't fit — the tripwire for a mis-read reflection arg.
    fn typeIdxOf(self: *Vm, w: u64) Error!u32 {
        return std.math.cast(u32, w) orelse
            self.failMsg("comptime reflection builtin: type word out of TypeId range (mis-read arg?)");
    }

    fn scalarMathUnary(builtin: inst_mod.BuiltinId, elem_ty: TypeId, raw: Reg) Reg {
        const x: f64 = @bitCast(raw);
        if (elem_ty == .f32) {
            const xf: f32 = @floatCast(x);
            const yf: f32 = switch (builtin) {
                .math_sqrt => @sqrt(xf),
                .math_floor => @floor(xf),
                .math_ceil => @ceil(xf),
                .math_trunc => @trunc(xf),
                .math_round => @round(xf),
                .math_sin => @sin(xf),
                .math_cos => @cos(xf),
                .math_tan => @tan(xf),
                .math_asin => std.math.asin(xf),
                .math_acos => std.math.acos(xf),
                .math_atan => std.math.atan(xf),
                .math_exp => @exp(xf),
                .math_exp2 => @exp2(xf),
                .math_log => @log(xf),
                .math_log2 => @log2(xf),
                .math_log10 => @log10(xf),
                else => unreachable,
            };
            return floatWord(.f32, @as(f64, yf));
        }
        const y: f64 = switch (builtin) {
            .math_sqrt => @sqrt(x),
            .math_floor => @floor(x),
            .math_ceil => @ceil(x),
            .math_trunc => @trunc(x),
            .math_round => @round(x),
            .math_sin => @sin(x),
            .math_cos => @cos(x),
            .math_tan => @tan(x),
            .math_asin => std.math.asin(x),
            .math_acos => std.math.acos(x),
            .math_atan => std.math.atan(x),
            .math_exp => @exp(x),
            .math_exp2 => @exp2(x),
            .math_log => @log(x),
            .math_log2 => @log2(x),
            .math_log10 => @log10(x),
            else => unreachable,
        };
        return floatWord(elem_ty, y);
    }

    fn scalarMathAbs(self: *Vm, elem_ty: TypeId, raw: Reg) Error!Reg {
        if (elem_ty == .f32 or elem_ty == .f64) {
            const x: f64 = @bitCast(raw);
            return floatWord(elem_ty, @abs(x));
        }
        const layout = try self.intLayout(elem_ty);
        const bits = layout.storageWord(raw);
        const shift: u6 = @intCast(64 - layout.width);
        const signed: i64 = @as(i64, @bitCast(bits << shift)) >> shift;
        const mag: u64 = if (signed < 0) @bitCast(-%signed) else @bitCast(signed);
        return layout.normalize(mag);
    }

    fn scalarMathBinary(builtin: inst_mod.BuiltinId, elem_ty: TypeId, raw_a: Reg, raw_b: Reg) Reg {
        const a: f64 = @bitCast(raw_a);
        const b: f64 = @bitCast(raw_b);
        if (elem_ty == .f32) {
            const af: f32 = @floatCast(a);
            const bf: f32 = @floatCast(b);
            const yf: f32 = switch (builtin) {
                .math_copysign => std.math.copysign(af, bf),
                .math_pow => std.math.pow(f32, af, bf),
                .math_atan2 => std.math.atan2(af, bf),
                else => unreachable,
            };
            return floatWord(.f32, @as(f64, yf));
        }
        const y: f64 = switch (builtin) {
            .math_copysign => std.math.copysign(a, b),
            .math_pow => std.math.pow(f64, a, b),
            .math_atan2 => std.math.atan2(a, b),
            else => unreachable,
        };
        return floatWord(elem_ty, y);
    }

    fn scalarMathFma(elem_ty: TypeId, raw_a: Reg, raw_b: Reg, raw_d: Reg) Reg {
        const a: f64 = @bitCast(raw_a);
        const b: f64 = @bitCast(raw_b);
        const d: f64 = @bitCast(raw_d);
        if (elem_ty == .f32) {
            return floatWord(.f32, @as(f64, @mulAdd(f32, @floatCast(a), @floatCast(b), @floatCast(d))));
        }
        return floatWord(elem_ty, @mulAdd(f64, a, b, d));
    }

    fn scalarMathSaturating(self: *Vm, builtin: inst_mod.BuiltinId, elem_ty: TypeId, raw_a: Reg, raw_b: Reg) Error!Reg {
        const layout = try self.intLayout(elem_ty);
        if (layout.signed) {
            const a_s: i128 = layout.int(layout.normalize(raw_a));
            const b_s: i128 = layout.int(layout.normalize(raw_b));
            const res: i128 = if (builtin == .math_saturating_add) a_s + b_s else a_s - b_s;
            const clamped = std.math.clamp(res, layout.bound(false), layout.bound(true));
            return layout.normalize(@as(u64, @truncate(@as(u128, @bitCast(clamped)))));
        }
        const a_u: u128 = layout.storageWord(raw_a);
        const b_u: u128 = layout.storageWord(raw_b);
        const max_u: u128 = if (layout.width == 64) std.math.maxInt(u64) else (@as(u128, 1) << @intCast(layout.width)) - 1;
        const res: u128 = if (builtin == .math_saturating_add)
            @min(a_u + b_u, max_u)
        else
            (if (a_u < b_u) 0 else a_u - b_u);
        return layout.normalize(@truncate(res));
    }

    fn scalarMinMax(self: *Vm, elem_ty: TypeId, raw_a: Reg, raw_b: Reg, is_min: bool) Error!Reg {
        if (elem_ty == .f32) {
            const af: f32 = @floatCast(@as(f64, @bitCast(raw_a)));
            const bf: f32 = @floatCast(@as(f64, @bitCast(raw_b)));
            const rf = if (is_min) floatMinNum(f32, af, bf) else floatMaxNum(f32, af, bf);
            return floatWord(.f32, @as(f64, rf));
        }
        if (elem_ty == .f64) {
            const a: f64 = @bitCast(raw_a);
            const b: f64 = @bitCast(raw_b);
            return @bitCast(if (is_min) floatMinNum(f64, a, b) else floatMaxNum(f64, a, b));
        }
        const layout = try self.intLayout(elem_ty);
        if (layout.signed) {
            const a_s: i64 = @bitCast(layout.normalize(raw_a));
            const b_s: i64 = @bitCast(layout.normalize(raw_b));
            return layout.normalize(@bitCast(if (is_min) @min(a_s, b_s) else @max(a_s, b_s)));
        }
        const a_u = layout.storageWord(raw_a);
        const b_u = layout.storageWord(raw_b);
        return layout.normalize(if (is_min) @min(a_u, b_u) else @max(a_u, b_u));
    }

    /// Service a comptime metatype `@` primitive (`meta.sx`'s `@rawDeclareType`/`@rawRegisterType`)
    /// natively on comptime memory. Returns the result word, or `null` for a
    /// builtin the VM doesn't model yet (caller bails).
    fn callBuiltinVm(self: *Vm, bi: inst_mod.BuiltinCall, ins_ty: TypeId, frame: *Frame, ref: usize, ref_types: []const TypeId) Error!?Reg {
        switch (bi.builtin) {
            .trap => return self.failMsg("comptime code reached @trap()"),
            .mem_copy, .mem_move, .mem_set, .mem_cmp => {
                const n = try self.memBuiltinLength(bi.args[2], frame, ref_types);
                if (n == 0) return @as(Reg, 0);
                const a = try self.memBuiltinRange(frame.get(bi.args[0].index()), n);
                if (bi.builtin == .mem_set) {
                    try self.touch(a, n, .write);
                    @memset(try self.machine.bytes(a, n), @truncate(frame.get(bi.args[1].index())));
                    return @as(Reg, 0);
                }
                const b = try self.memBuiltinRange(frame.get(bi.args[1].index()), n);
                if (bi.builtin == .mem_cmp) {
                    try self.touch(a, n, .read);
                    try self.touch(b, n, .read);
                    return switch (std.mem.order(u8, try self.machine.bytes(a, n), try self.machine.bytes(b, n))) {
                        .lt => @as(Reg, @bitCast(@as(i64, -1))),
                        .eq => @as(Reg, 0),
                        .gt => @as(Reg, 1),
                    };
                }
                try self.touch(b, n, .read);
                try self.touch(a, n, .write);
                const d = try self.machine.bytes(a, n);
                const src = try self.machine.bytes(b, n);
                if (a < b) std.mem.copyForwards(u8, d, src) else std.mem.copyBackwards(u8, d, src);
                return @as(Reg, 0);
            },
            // `declare(name)` and `define(handle, info)` are plain sx in
            // `modules/std/meta.sx` over the compiler-API primitives
            // `declare_type` / `register_type` (`callCompilerFn`).
            //
            // type_name(x) → the type's name as a string. The arg is a Type value
            // (`.type_value` word = a TypeId) or an Any box (`{tag@0, value@8}` whose
            // tag IS the boxed value's type, unless tag == type_value: then the boxed
            // Type's id is in the value slot).
            .type_name => {
                const table = try self.requireTable();
                if (bi.args.len < 1) return self.failMsg("comptime type_name: missing argument");
                const tid = try self.reflectArgTypeId(try self.refTy(ref_types, bi.args[0]), frame.get(bi.args[0].index()));
                return try self.makeStringValue(table, table.formatTypeName(self.machine.arena.allocator(), tid, null));
            },
            .read_integer => {
                const table = try self.requireTable();
                const av = frame.get(bi.args[0].index());
                const data = try self.machine.readWord(av, 8);
                const tag = try self.machine.readWord(av + 8, 8);
                const tid = TypeId.fromIndex(try self.typeIdxOf(tag));
                return try self.readField(table, data, tid);
            },
            // type_is_unsigned(x) → is x's type an unsigned int? Resolves the TypeId
            // the same way as type_name (a `.type_value` word, or an Any box whose tag
            // IS the boxed value's type), then queries `isUnsignedInt`.
            .is_unsigned => {
                const table = try self.requireTable();
                if (bi.args.len < 1) return self.failMsg("comptime type_is_unsigned: missing argument");
                const tid = try self.reflectArgTypeId(try self.refTy(ref_types, bi.args[0]), frame.get(bi.args[0].index()));
                return @as(Reg, @intFromBool(table.isUnsignedInt(tid)));
            },
            // Runtime-Type scalar reflection: the tag resolves the same
            // way type_name's does; answers come straight from the type table.
            .@"rt_@sizeOf", .@"rt_@alignOf", .rt_is_flags, .rt_member_count, .rt_variant_tag_type, .rt_slice_len_info, .rt_optional_probe => {
                const table = try self.requireTable();
                if (bi.args.len < 1) return self.failMsg("comptime reflection: missing argument");
                const tid = try self.reflectArgTypeId(try self.refTy(ref_types, bi.args[0]), frame.get(bi.args[0].index()));
                return switch (bi.builtin) {
                    .@"rt_@sizeOf" => @as(Reg, @intCast(table.typeSizeBytes(tid))),
                    .@"rt_@alignOf" => @as(Reg, @intCast(table.typeAlignBytes(tid))),
                    .rt_is_flags => blk: {
                        if (!tid.isBuiltin()) {
                            const i = table.get(tid);
                            if (i == .@"enum") break :blk @as(Reg, @intFromBool(i.@"enum".is_flags));
                        }
                        break :blk 0;
                    },
                    .rt_member_count => @as(Reg, @intCast(table.memberCount(tid) orelse 0)),
                    .rt_variant_tag_type => @as(Reg, (table.variantTagType(tid) orelse TypeId.i64).index()),
                    .rt_slice_len_info => @as(Reg, @bitCast(table.sliceLenInfo(tid))),
                    .rt_optional_probe => @as(Reg, @bitCast(table.optionalProbe(tid) orelse 0)),
                    else => unreachable,
                };
            },
            .rt_member_type, .rt_field_offset => {
                const table = try self.requireTable();
                if (bi.args.len < 2) return self.failMsg("comptime reflection: missing arguments");
                const tid = try self.reflectArgTypeId(try self.refTy(ref_types, bi.args[0]), frame.get(bi.args[0].index()));
                const idx: i64 = @bitCast(frame.get(bi.args[1].index()));
                return switch (bi.builtin) {
                    .rt_member_type => @as(Reg, (table.memberType(tid, idx) orelse TypeId.void).index()),
                    .rt_field_offset => @as(Reg, @intCast(table.memberOffsetBytes(tid, idx) orelse 0)),
                    else => unreachable,
                };
            },
            .rt_type_eq => {
                if (bi.args.len < 2) return self.failMsg("comptime @typeEq: expected two arguments");
                const ta = try self.reflectArgTypeId(try self.refTy(ref_types, bi.args[0]), frame.get(bi.args[0].index()));
                const tb = try self.reflectArgTypeId(try self.refTy(ref_types, bi.args[1]), frame.get(bi.args[1].index()));
                return @as(Reg, @intFromBool((try self.requireTable()).sameType(ta, tb)));
            },
            // `@typeInfo($T)` → reflect a type INTO a TypeInfo VALUE (the inverse
            // of define's decode). The arg folded to a `const_type` (a
            // `.type_value` word = the source TypeId); build it in comptime memory.
            .@"@typeInfo" => {
                const table = try self.requireTable();
                if (bi.args.len != 1) return self.failMsg("comptime @typeInfo: expected (Type)");
                const tid = try self.reflectArgTypeId(try self.refTy(ref_types, bi.args[0]), frame.get(bi.args[0].index()));
                return try self.buildTypeInfo(table, ins_ty, tid);
            },
            .math_sqrt,
            .math_floor,
            .math_ceil,
            .math_trunc,
            .math_round,
            .math_sin,
            .math_cos,
            .math_tan,
            .math_asin,
            .math_acos,
            .math_atan,
            .math_exp,
            .math_exp2,
            .math_log,
            .math_log2,
            .math_log10,
            => {
                if (bi.args.len < 1) return self.failMsg("comptime math: missing argument");
                const table = try self.requireTable();
                const src = frame.get(bi.args[0].index());
                if (vectorOf(table, ins_ty)) |v| {
                    const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                    const dst = self.slotFor(table, frame, ref, ins_ty);
                    for (0..v.length) |i| {
                        const off = @as(Addr, @intCast(i)) * esz;
                        const lane = try self.readField(table, src + off, v.element);
                        try self.writeField(table, dst + off, v.element, scalarMathUnary(bi.builtin, v.element, lane));
                    }
                    return dst;
                }
                return scalarMathUnary(bi.builtin, ins_ty, src);
            },
            .math_abs => {
                if (bi.args.len < 1) return self.failMsg("comptime math: missing argument");
                const table = try self.requireTable();
                const src = frame.get(bi.args[0].index());
                if (vectorOf(table, ins_ty)) |v| {
                    const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                    const dst = self.slotFor(table, frame, ref, ins_ty);
                    for (0..v.length) |i| {
                        const off = @as(Addr, @intCast(i)) * esz;
                        const lane = try self.readField(table, src + off, v.element);
                        try self.writeField(table, dst + off, v.element, try self.scalarMathAbs(v.element, lane));
                    }
                    return dst;
                }
                return try self.scalarMathAbs(ins_ty, src);
            },
            .math_copysign, .math_pow, .math_atan2 => {
                if (bi.args.len < 2) return self.failMsg("comptime math: missing argument");
                const table = try self.requireTable();
                const a = frame.get(bi.args[0].index());
                const b = frame.get(bi.args[1].index());
                if (vectorOf(table, ins_ty)) |v| {
                    const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                    const dst = self.slotFor(table, frame, ref, ins_ty);
                    for (0..v.length) |i| {
                        const off = @as(Addr, @intCast(i)) * esz;
                        const la = try self.readField(table, a + off, v.element);
                        const lb = try self.readField(table, b + off, v.element);
                        try self.writeField(table, dst + off, v.element, scalarMathBinary(bi.builtin, v.element, la, lb));
                    }
                    return dst;
                }
                return scalarMathBinary(bi.builtin, ins_ty, a, b);
            },
            .math_fma => {
                if (bi.args.len < 3) return self.failMsg("comptime math: missing argument");
                const table = try self.requireTable();
                const a = frame.get(bi.args[0].index());
                const b = frame.get(bi.args[1].index());
                const d = frame.get(bi.args[2].index());
                if (vectorOf(table, ins_ty)) |v| {
                    const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                    const dst = self.slotFor(table, frame, ref, ins_ty);
                    for (0..v.length) |i| {
                        const off = @as(Addr, @intCast(i)) * esz;
                        const la = try self.readField(table, a + off, v.element);
                        const lb = try self.readField(table, b + off, v.element);
                        const ld = try self.readField(table, d + off, v.element);
                        try self.writeField(table, dst + off, v.element, scalarMathFma(v.element, la, lb, ld));
                    }
                    return dst;
                }
                return scalarMathFma(ins_ty, a, b, d);
            },
            .math_add_overflow, .math_sub_overflow, .math_mul_overflow => {
                if (bi.args.len < 2) return self.failMsg("comptime math: missing argument");
                const table = try self.requireTable();
                const arg_ty = try self.refTy(ref_types, bi.args[0]);
                const layout = try self.intLayout(arg_ty);
                const raw_a = frame.get(bi.args[0].index());
                const raw_b = frame.get(bi.args[1].index());
                var wrapped: u64 = 0;
                var overflow: bool = false;
                if (layout.signed) {
                    const a_s: i128 = layout.int(layout.normalize(raw_a));
                    const b_s: i128 = layout.int(layout.normalize(raw_b));
                    const res: i128 = switch (bi.builtin) {
                        .math_add_overflow => a_s + b_s,
                        .math_sub_overflow => a_s - b_s,
                        .math_mul_overflow => a_s * b_s,
                        else => unreachable,
                    };
                    overflow = res < layout.bound(false) or res > layout.bound(true);
                    wrapped = layout.normalize(@as(u64, @truncate(@as(u128, @bitCast(res)))));
                } else {
                    const a_u: u128 = layout.storageWord(raw_a);
                    const b_u: u128 = layout.storageWord(raw_b);
                    const max_u: u128 = if (layout.width == 64) std.math.maxInt(u64) else (@as(u128, 1) << @intCast(layout.width)) - 1;
                    switch (bi.builtin) {
                        .math_add_overflow => {
                            const res = a_u + b_u;
                            overflow = res > max_u;
                            wrapped = layout.normalize(@truncate(res));
                        },
                        .math_sub_overflow => {
                            overflow = a_u < b_u;
                            wrapped = layout.normalize(@as(u64, @truncate(a_u)) -% @as(u64, @truncate(b_u)));
                        },
                        .math_mul_overflow => {
                            const res = a_u * b_u;
                            overflow = res > max_u;
                            wrapped = layout.normalize(@truncate(res));
                        },
                        else => unreachable,
                    }
                }
                const addr = self.machine.allocBytes(table.typeSizeBytes(ins_ty), table.typeAlignBytes(ins_ty));
                try self.writeField(table, addr + fieldOffset(table, ins_ty, 0), arg_ty, wrapped);
                try self.writeField(table, addr + fieldOffset(table, ins_ty, 1), .bool, if (overflow) 1 else 0);
                return addr;
            },
            .math_saturating_add, .math_saturating_sub => {
                if (bi.args.len < 2) return self.failMsg("comptime math: missing argument");
                const table = try self.requireTable();
                const a = frame.get(bi.args[0].index());
                const b = frame.get(bi.args[1].index());
                if (vectorOf(table, ins_ty)) |v| {
                    const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                    const dst = self.slotFor(table, frame, ref, ins_ty);
                    for (0..v.length) |i| {
                        const off = @as(Addr, @intCast(i)) * esz;
                        const la = try self.readField(table, a + off, v.element);
                        const lb = try self.readField(table, b + off, v.element);
                        try self.writeField(table, dst + off, v.element, try self.scalarMathSaturating(bi.builtin, v.element, la, lb));
                    }
                    return dst;
                }
                return try self.scalarMathSaturating(bi.builtin, ins_ty, a, b);
            },
            .simd_mask => {
                const table = try self.requireTable();
                if (bi.args.len < 1) return self.failMsg("comptime @simdMask: missing argument");
                const vec_ty = try self.refTy(ref_types, bi.args[0]);
                const v = vectorOf(table, vec_ty) orelse return self.failMsg("comptime @simdMask: expected a bool vector");
                const base = frame.get(bi.args[0].index());
                var mask: u64 = 0;
                for (0..v.length) |i| {
                    if ((try self.machine.readWord(base + @as(Addr, @intCast(i)), 1)) != 0)
                        mask |= @as(u64, 1) << @intCast(i);
                }
                return normalizeWord(table, ins_ty, mask);
            },
            .simd_select => {
                const table = try self.requireTable();
                if (bi.args.len < 3) return self.failMsg("comptime @simdSelect: missing argument");
                const v = vectorOf(table, ins_ty) orelse return self.failMsg("comptime @simdSelect: expected a vector");
                const esz = table.typeSizeBytes(v.element);
                const cond_addr = frame.get(bi.args[0].index());
                const a_addr = frame.get(bi.args[1].index());
                const b_addr = frame.get(bi.args[2].index());
                const dst = self.slotFor(table, frame, ref, ins_ty);
                for (0..v.length) |i| {
                    const take_a = (try self.machine.readWord(cond_addr + @as(Addr, @intCast(i)), 1)) != 0;
                    const off: Addr = @as(Addr, @intCast(i)) * @as(Addr, @intCast(esz));
                    const src_lane = (if (take_a) a_addr else b_addr) + off;
                    @memcpy(try self.machine.bytes(dst + off, esz), try self.machine.bytes(src_lane, esz));
                }
                return dst;
            },
            .simd_min, .simd_max => {
                const table = try self.requireTable();
                if (bi.args.len < 2) return self.failMsg("comptime @simdMin/@simdMax: missing argument");
                const v = vectorOf(table, ins_ty) orelse return self.failMsg("comptime @simdMin/@simdMax: expected a vector");
                const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                const a_addr = frame.get(bi.args[0].index());
                const b_addr = frame.get(bi.args[1].index());
                const dst = self.slotFor(table, frame, ref, ins_ty);
                const is_min = bi.builtin == .simd_min;
                for (0..v.length) |i| {
                    const off = @as(Addr, @intCast(i)) * esz;
                    const la = try self.readField(table, a_addr + off, v.element);
                    const lb = try self.readField(table, b_addr + off, v.element);
                    try self.writeField(table, dst + off, v.element, try self.scalarMinMax(v.element, la, lb, is_min));
                }
                return dst;
            },
            .simd_reduce_add => {
                const table = try self.requireTable();
                if (bi.args.len < 1) return self.failMsg("comptime @simdReduceAdd: missing argument");
                const vec_ty = try self.refTy(ref_types, bi.args[0]);
                const v = vectorOf(table, vec_ty) orelse return self.failMsg("comptime @simdReduceAdd: expected a vector");
                const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                const base = frame.get(bi.args[0].index());
                if (v.element == .f32) {
                    var acc: f32 = -0.0;
                    for (0..v.length) |i| {
                        const lane: f64 = @bitCast(try self.readField(table, base + @as(Addr, @intCast(i)) * esz, .f32));
                        acc += @as(f32, @floatCast(lane));
                    }
                    return floatWord(.f32, @as(f64, acc));
                }
                if (v.element == .f64) {
                    var acc: f64 = -0.0;
                    for (0..v.length) |i| {
                        const lane: f64 = @bitCast(try self.readField(table, base + @as(Addr, @intCast(i)) * esz, .f64));
                        acc += lane;
                    }
                    return @bitCast(acc);
                }
                const layout = try self.intLayout(v.element);
                var acc: u64 = 0;
                for (0..v.length) |i| {
                    acc +%= try self.readField(table, base + @as(Addr, @intCast(i)) * esz, v.element);
                }
                return layout.normalize(acc);
            },
            .simd_reduce_min, .simd_reduce_max => {
                const table = try self.requireTable();
                if (bi.args.len < 1) return self.failMsg("comptime @simdReduceMin/@simdReduceMax: missing argument");
                const vec_ty = try self.refTy(ref_types, bi.args[0]);
                const v = vectorOf(table, vec_ty) orelse return self.failMsg("comptime @simdReduceMin/@simdReduceMax: expected a vector");
                if (v.length == 0) return self.failMsg("comptime @simdReduceMin/@simdReduceMax: empty vector");
                const esz: Addr = @intCast(table.typeSizeBytes(v.element));
                const base = frame.get(bi.args[0].index());
                const is_min = bi.builtin == .simd_reduce_min;
                var acc = try self.readField(table, base, v.element);
                for (1..v.length) |i| {
                    const lane = try self.readField(table, base + @as(Addr, @intCast(i)) * esz, v.element);
                    acc = try self.scalarMinMax(v.element, acc, lane, is_min);
                }
                return acc;
            },
            .bit_leading_zeros, .bit_trailing_zeros, .bit_count_ones => {
                if (bi.args.len < 1) return self.failMsg("comptime bit op: missing argument");
                const layout = try self.intLayout(try self.refTy(ref_types, bi.args[0]));
                const bits = layout.storageWord(frame.get(bi.args[0].index()));
                return switch (bi.builtin) {
                    .bit_leading_zeros => @as(Reg, @clz(bits)) - (64 - @as(Reg, layout.width)),
                    .bit_trailing_zeros => if (bits == 0) layout.width else @ctz(bits),
                    .bit_count_ones => @popCount(bits),
                    else => unreachable,
                };
            },
            .bit_byte_swap => {
                if (bi.args.len < 1) return self.failMsg("comptime bit op: missing argument");
                const layout = try self.intLayout(try self.refTy(ref_types, bi.args[0]));
                const bits = layout.storageWord(frame.get(bi.args[0].index()));
                const swapped: u64 = switch (layout.width) {
                    8 => bits,
                    16 => @byteSwap(@as(u16, @truncate(bits))),
                    32 => @byteSwap(@as(u32, @truncate(bits))),
                    64 => @byteSwap(bits),
                    else => return self.failMsg("comptime @bitByteSwap: width must be 8, 16, 32, or 64"),
                };
                return layout.normalize(swapped);
            },
            .bit_reverse => {
                if (bi.args.len < 1) return self.failMsg("comptime bit op: missing argument");
                const layout = try self.intLayout(try self.refTy(ref_types, bi.args[0]));
                const bits = layout.storageWord(frame.get(bi.args[0].index()));
                const shift: u6 = @intCast(64 - layout.width);
                return layout.normalize(@bitReverse(bits) >> shift);
            },
            .bit_rotate_left, .bit_rotate_right => {
                if (bi.args.len < 2) return self.failMsg("comptime bit op: missing argument");
                const layout = try self.intLayout(try self.refTy(ref_types, bi.args[0]));
                const bits = layout.storageWord(frame.get(bi.args[0].index()));
                const amt = layout.storageWord(frame.get(bi.args[1].index())) % layout.width;
                if (amt == 0) return layout.normalize(bits);
                const lo: u6 = @intCast(amt);
                const hi: u6 = @intCast(layout.width - amt);
                const mask: u64 = if (layout.width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(layout.width)) - 1;
                const rotated = if (bi.builtin == .bit_rotate_left)
                    ((bits << lo) | (bits >> hi)) & mask
                else
                    ((bits >> lo) | (bits << hi)) & mask;
                return layout.normalize(rotated);
            },
            else => return null, // not modeled on the VM yet → caller bails
        }
    }

    /// One word of a TypeInfo member element, tagged by how it is written.
    const Word = union(enum) { text: []const u8, ty: TypeId, num: i64 };

    /// The `MemberInfo` words of error member `m`: its interned identity, then
    /// the owner / name / payload that identity looks up.
    fn errorRow(table: *const types.TypeTable, m: u32) [4]Word {
        return .{
            .{ .num = @intCast(m) },
            .{ .ty = table.memberOwnerType(m) },
            .{ .text = table.getTagName(m) },
            .{ .ty = table.memberPayload(m) },
        };
    }

    /// Reflect type `tid` INTO a `TypeInfo` VALUE built in comptime memory — the
    /// inverse of the sx `define` (which calls `register_type`). Layouts come
    /// from `result_ty` (the prelude's `TypeInfo`): the variant is found BY NAME,
    /// its payload struct by field index, and a member slice's element words in
    /// the element struct's own field order. `define(declare(n), @typeInfo(T))`
    /// round-trips to a byte-identical nominal copy.
    fn buildTypeInfo(self: *Vm, table: *const types.TypeTable, result_ty: TypeId, tid: TypeId) Error!Reg {
        if (result_ty.isBuiltin() or table.get(result_ty) != .@"enum")
            return self.failMsg("comptime @typeInfo: result type is not the TypeInfo enum");
        const ti = table.get(result_ty).@"enum";
        if (ti.layout != null)
            return self.failMsg("comptime @typeInfo: TypeInfo result has a stated layout (unexpected layout)");
        if (tid == .unresolved)
            return self.failMsg("comptime @typeInfo: unresolved type");

        // Decode tid into its TypeInfo variant NAME + a payload writer.
        // EXHAUSTIVE over the type-table kinds — a new kind fails here until
        // classified.
        const Payload = union(enum) {
            none,
            int: struct { bits: i64, signed: bool },
            float: struct { bits: i64 },
            elem_len: struct { elem: TypeId, len: i64 }, // vector
            array: struct { elem: TypeId, len: i64, sentinel: ?i64 },
            terminated: struct { elem: TypeId, sentinel: ?i64 }, // slice/pointer/many_pointer
            one_type: TypeId, // optional
            rows: []const []const Word, // one element struct per member
            variants: struct { rows: []const []const Word, tag: TypeId }, // an enum: its variants, then `tag`/`tagOffset`
        };
        var rows = std.ArrayList([]const Word).empty;
        defer {
            for (rows.items) |r| self.gpa.free(r);
            rows.deinit(self.gpa);
        }
        const oom = "comptime @typeInfo: out of memory";
        const Row = struct {
            fn push(vm: *Vm, list: *std.ArrayList([]const Word), words: []const Word) Error!void {
                const owned = vm.gpa.dupe(Word, words) catch return vm.failMsg(oom);
                list.append(vm.gpa, owned) catch return vm.failMsg(oom);
            }
        };

        var vname: []const u8 = undefined;
        var payload: Payload = .none;
        if (table.integerLayout(tid)) |integer| {
            vname = "int";
            payload = .{ .int = .{ .bits = integer.width, .signed = integer.signed } };
        } else switch (table.get(tid)) {
            .signed, .unsigned, .usize, .isize => unreachable,
            .f32 => {
                vname = "float";
                payload = .{ .float = .{ .bits = 32 } };
            },
            .f64 => {
                vname = "float";
                payload = .{ .float = .{ .bits = 64 } };
            },
            .bool => vname = "bool",
            .void => vname = "void",
            .any => vname = "any",
            .noreturn => vname = "noreturn",
            .type_value, .unresolved => vname = "typeValue",
            .@"enum" => |e| {
                if (table.reflectedErrorMembers(tid)) |members| {
                    vname = "error";
                    for (members) |m| try Row.push(self, &rows, &errorRow(table, m));
                } else {
                    vname = "enum";
                    for (e.variants, 0..) |v, i| try Row.push(self, &rows, &.{
                        .{ .text = table.getString(v.name) },
                        .{ .ty = v.payload },
                        .{ .num = table.memberValue(tid, @intCast(i)) orelse @intCast(i) },
                    });
                    payload = .{ .variants = .{ .rows = rows.items, .tag = e.tag_type } };
                }
                if (payload == .none) payload = .{ .rows = rows.items };
            },
            .@"struct" => |st| {
                vname = "struct";
                for (st.fields, 0..) |f, i| try Row.push(self, &rows, &.{
                    .{ .text = table.getString(f.name) },
                    .{ .ty = f.ty },
                    .{ .num = @intCast(fieldOffset(table, tid, @intCast(i))) },
                    .{ .num = @intCast(i) },
                });
                payload = .{ .rows = rows.items };
            },
            .@"union" => |u| {
                vname = "union";
                for (u.fields) |f| try Row.push(self, &rows, &.{
                    .{ .text = table.getString(f.name) },
                    .{ .ty = f.ty },
                });
                payload = .{ .rows = rows.items };
            },
            .@"error" => |e| {
                vname = "error";
                for (e.tags) |m| try Row.push(self, &rows, &errorRow(table, m));
                payload = .{ .rows = rows.items };
            },
            .failable => vname = "void",
            .array => |a| {
                vname = "array";
                payload = .{ .array = .{ .elem = a.element, .len = @intCast(a.length), .sentinel = a.sentinel } };
            },
            .vector => |v| {
                vname = "vector";
                payload = .{ .elem_len = .{ .elem = v.element, .len = @intCast(v.length) } };
            },
            .slice => |sl| {
                vname = "slice";
                payload = .{ .terminated = .{ .elem = sl.element, .sentinel = sl.sentinel } };
            },
            .pointer => |p| {
                vname = "pointer";
                payload = .{ .terminated = .{ .elem = p.pointee, .sentinel = null } };
            },
            .many_pointer => |mp| {
                vname = "manyPointer";
                payload = .{ .terminated = .{ .elem = mp.element, .sentinel = mp.sentinel } };
            },
            .optional => |o| {
                vname = "optional";
                payload = .{ .one_type = o.child };
            },
            .function => vname = "function",
            .closure => vname = "closure",
            .protocol => vname = "protocol",
            .pack => vname = "pack",
        }

        // Find the variant ordinal by NAME in the result TypeInfo enum.
        const tag: u32 = blk: {
            for (ti.variants, 0..) |f, i| {
                if (std.mem.eql(u8, table.getString(f.name), vname)) break :blk @intCast(i);
            }
            return self.failMsg("comptime @typeInfo: TypeInfo has no variant for this kind");
        };
        const payload_ty = ti.variants[tag].payload;

        // Materialize the payload (if any) into comptime memory.
        var pinfo: Addr = 0;
        var has_payload = true;
        switch (payload) {
            .none => has_payload = false,
            .int => |iv| {
                pinfo = try self.allocZeroed(table, payload_ty);
                try self.writePayloadField(table, payload_ty, pinfo, 0, @as(Reg, @bitCast(iv.bits)));
                try self.writePayloadField(table, payload_ty, pinfo, 1, @intFromBool(iv.signed));
            },
            .float => |fv| {
                pinfo = try self.allocZeroed(table, payload_ty);
                try self.writePayloadField(table, payload_ty, pinfo, 0, @as(Reg, @bitCast(fv.bits)));
            },
            .elem_len => |el| {
                pinfo = try self.allocZeroed(table, payload_ty);
                try self.writePayloadField(table, payload_ty, pinfo, 0, @as(Reg, el.elem.index()));
                try self.writePayloadField(table, payload_ty, pinfo, 1, @as(Reg, @bitCast(el.len)));
            },
            .array => |a| {
                pinfo = try self.allocZeroed(table, payload_ty);
                try self.writePayloadField(table, payload_ty, pinfo, 0, @as(Reg, a.elem.index()));
                try self.writePayloadField(table, payload_ty, pinfo, 1, @as(Reg, @bitCast(a.len)));
                try self.writePayloadSentinel(table, payload_ty, pinfo, 2, a.sentinel);
            },
            .terminated => |t| {
                pinfo = try self.allocZeroed(table, payload_ty);
                try self.writePayloadField(table, payload_ty, pinfo, 0, @as(Reg, t.elem.index()));
                try self.writePayloadSentinel(table, payload_ty, pinfo, 1, t.sentinel);
            },
            .one_type => |t| {
                pinfo = try self.allocZeroed(table, payload_ty);
                try self.writePayloadField(table, payload_ty, pinfo, 0, @as(Reg, t.index()));
            },
            .rows => |rs| pinfo = try self.buildMembersPayload(table, payload_ty, rs, null),
            .variants => |vs| pinfo = try self.buildMembersPayload(table, payload_ty, vs.rows, vs.tag),
        }

        // TypeInfo { tag, payload }.
        const ti_size = table.typeSizeBytes(result_ty);
        const ti_addr = self.machine.allocBytes(ti_size, table.typeAlignBytes(result_ty));
        @memset(try self.machine.bytes(ti_addr, ti_size), 0);
        try self.writeField(table, ti_addr, ti.tag_type, @as(Reg, tag));
        if (has_payload) {
            const tag_size: Addr = @intCast(table.typeSizeBytes(ti.tag_type));
            try self.writeField(table, ti_addr + tag_size, payload_ty, pinfo);
        }
        return @as(Reg, ti_addr);
    }

    fn allocZeroed(self: *Vm, table: *const types.TypeTable, ty: TypeId) Error!Addr {
        const size = table.typeSizeBytes(ty);
        const a = self.machine.allocBytes(size, table.typeAlignBytes(ty));
        @memset(try self.machine.bytes(a, size), 0);
        return a;
    }

    fn writePayloadField(self: *Vm, table: *const types.TypeTable, payload_ty: TypeId, base: Addr, idx: u32, val: Reg) Error!void {
        if (payload_ty.isBuiltin() or table.get(payload_ty) != .@"struct" or table.get(payload_ty).@"struct".fields.len <= idx)
            return self.failMsg("comptime @typeInfo: payload shape mismatch (the prelude TypeInfo drifted from the record builder)");
        const fty = table.get(payload_ty).@"struct".fields[idx].ty;
        try self.writeField(table, base + fieldOffset(table, payload_ty, idx), fty, val);
    }

    /// Write a terminator into the `?i64` field `idx` of a zeroed info payload;
    /// the zeroed field already reads as null.
    fn writePayloadSentinel(self: *Vm, table: *const types.TypeTable, payload_ty: TypeId, base: Addr, idx: u32, sentinel: ?i64) Error!void {
        const x = sentinel orelse return;
        if (payload_ty.isBuiltin() or table.get(payload_ty) != .@"struct" or table.get(payload_ty).@"struct".fields.len <= idx)
            return self.failMsg("comptime @typeInfo: payload shape mismatch (the prelude TypeInfo drifted from the record builder)");
        const fty = table.get(payload_ty).@"struct".fields[idx].ty;
        if (fty.isBuiltin() or table.get(fty) != .optional)
            return self.failMsg("comptime @typeInfo: sentinel field is not an optional (the prelude TypeInfo drifted from the record builder)");
        const child = table.get(fty).optional.child;
        const at = base + fieldOffset(table, payload_ty, idx);
        try self.writeField(table, at, child, @bitCast(x));
        try self.machine.writeWord(at + table.typeSizeBytes(child), 1, 1);
    }

    /// Build a `{ <slice> }` info payload from one word row per member. A row
    /// fills the element struct's fields in declaration order, so the element
    /// shape and the row width must agree.
    /// `tag` is an enum's tag type, written after the member slice with the
    /// tag's offset (0: the tag is the value's first word).
    fn buildMembersPayload(self: *Vm, table: *const types.TypeTable, payload_ty: TypeId, rows: []const []const Word, tag: ?TypeId) Error!Addr {
        const want_fields: usize = if (tag != null) 3 else 1;
        if (payload_ty.isBuiltin() or table.get(payload_ty) != .@"struct" or table.get(payload_ty).@"struct".fields.len != want_fields)
            return self.failMsg("comptime @typeInfo: TypeInfo payload is not the expected info struct");
        const pfields = table.get(payload_ty).@"struct".fields;
        const slice_field_ty = pfields[0].ty;
        if (slice_field_ty.isBuiltin() or table.get(slice_field_ty) != .slice)
            return self.failMsg("comptime @typeInfo: info struct field is not a slice");
        const elem_ty = table.get(slice_field_ty).slice.element;
        if (elem_ty.isBuiltin() or table.get(elem_ty) != .@"struct")
            return self.failMsg("comptime @typeInfo: member element is not an info struct");
        const elem_fields = table.get(elem_ty).@"struct".fields;
        const elem_size: Addr = @intCast(table.typeSizeBytes(elem_ty));

        const data = self.machine.allocBytes(@intCast(elem_size * @as(Addr, @intCast(@max(rows.len, 1)))), table.typeAlignBytes(elem_ty));
        for (rows, 0..) |row, i| {
            if (row.len != elem_fields.len)
                return self.failMsg("comptime @typeInfo: member element shape mismatch (the prelude TypeInfo drifted from the record builder)");
            const elem = data + @as(Addr, @intCast(i)) * elem_size;
            @memset(try self.machine.bytes(elem, @intCast(elem_size)), 0);
            for (row, 0..) |word, f| {
                const fty = elem_fields[f].ty;
                const val: Reg = switch (word) {
                    .text => |t| try self.makeStringValue(table, t),
                    .ty => |t| @as(Reg, t.index()),
                    .num => |n| @as(Reg, @bitCast(n)),
                };
                try self.writeField(table, elem + fieldOffset(table, elem_ty, @intCast(f)), fty, val);
            }
        }

        const slice = try self.makeSlice(table, slice_field_ty, data, @intCast(rows.len));
        const pinfo = try self.allocZeroed(table, payload_ty);
        try self.writeField(table, pinfo + fieldOffset(table, payload_ty, 0), slice_field_ty, slice);
        if (tag) |t| {
            try self.writeField(table, pinfo + fieldOffset(table, payload_ty, 1), pfields[1].ty, @as(Reg, t.index()));
            try self.writeField(table, pinfo + fieldOffset(table, payload_ty, 2), pfields[2].ty, 0);
        }
        return pinfo;
    }

    // ── Reg → Value bridge ──────────────────────────────────────────────────
    //
    // The VM computes over `Reg` words; the host consumes a comptime result as a
    // first-class `Value`. This boundary converts the VM's result Reg (+ comptime
    // memory) → a `Value`. Covers scalars + strings + structs; other aggregate
    // shapes bail loudly (added as callers surface them).

    /// How a value bridges. A RESULT escapes into the runtime image, where a
    /// slice into comptime memory has no placement, so it does not bridge; a
    /// SNAPSHOT stays host-side: it carries a slice's elements themselves, and
    /// leaves out an interface handle, which points into the evaluation's memory.
    const BridgeMode = enum { escape, snapshot };

    /// Convert a VM `Reg` (+ comptime memory) of type `ty` into a `Value`.
    /// Strings/aggregates are deep-copied into `alloc` (they must outlive comptime memory).
    pub fn regToValue(self: *Vm, alloc: std.mem.Allocator, table: *const types.TypeTable, reg: Reg, ty: TypeId) Error!Value {
        return self.bridgeValue(alloc, table, reg, ty, .escape);
    }

    /// The snapshot form of a VM object: `regToValue` with slices as element
    /// aggregates — the inverse of `materializeValue`.
    pub fn snapshotValue(self: *Vm, alloc: std.mem.Allocator, table: *const types.TypeTable, reg: Reg, ty: TypeId) Error!Value {
        return self.bridgeValue(alloc, table, reg, ty, .snapshot);
    }

    fn bridgeValue(self: *Vm, alloc: std.mem.Allocator, table: *const types.TypeTable, reg: Reg, ty: TypeId, mode: BridgeMode) Error!Value {
        switch (kindOf(table, ty)) {
            .word => {
                if (isFloat(ty)) return .{ .float = @bitCast(reg) };
                if (ty == .bool) return .{ .boolean = reg != 0 };
                // A `Type` value word is a `TypeId` index → the first-class
                // `.type_tag` Value the host uses for Type values.
                if (ty == .type_value) return .{ .type_tag = TypeId.fromIndex(@intCast(reg)) };
                // A function-typed word is an encoded func-ref; map it back to
                // `.func_ref` (or `.null_val` for the null word) so the host
                // serializes it correctly (e.g. the comptime-global func-ref
                // rejection diagnostic).
                if (isFuncRefType(table, ty)) {
                    return if (funcRefToId(reg)) |fid| .{ .func_ref = fid } else .null_val;
                }
                // A pointer word is an address in comptime memory; the image
                // wants a symbol, so it escapes (see the section below).
                if (escapePointee(table, ty)) |pointee| return self.escapePointer(alloc, table, reg, pointee);
                if (isPointerish(table, ty))
                    return self.failFmt("escape: a '{s}' referent has no layout to walk", .{table.typeName(ty)});
                return .{ .int = @bitCast(normalizeWord(table, ty, reg)) };
            },
            .aggregate => {
                // A view into a global keeps pointing into that global.
                if (mode == .escape) if (table.sliceInfoOf(ty)) |sl| {
                    const data = try self.sliceData(table, reg);
                    if (self.globalInstanceAt(data) != null) {
                        const out = alloc.alloc(Value, 2) catch return self.failMsg("reg→value: out of memory (slice)");
                        out[0] = try self.escapePointer(alloc, table, data, sl.element);
                        out[1] = .{ .int = @intCast(try self.sliceLen(table, ty, reg)) };
                        return .{ .aggregate = out };
                    }
                };
                if (ty == .string or ty == .string_z) {
                    const src = try self.machine.bytes(try self.sliceData(table, reg), @intCast(try self.sliceLen(table, ty, reg)));
                    return .{ .string = alloc.dupe(u8, src) catch return self.failMsg("reg→value: out of memory (string)") };
                }
                const info = table.get(ty);
                if (info == .@"struct" and info.@"struct".is_protocol)
                    return if (mode == .snapshot) .undef else self.escapeProtocolValue(alloc, table, reg, ty);
                if (info == .@"struct") {
                    const out = alloc.alloc(Value, info.@"struct".fields.len) catch return self.failMsg("reg→value: out of memory (struct)");
                    for (info.@"struct".fields, 0..) |f, i| {
                        const fr = try self.readField(table, reg + fieldOffset(table, ty, @intCast(i)), f.ty);
                        out[i] = try self.bridgeValue(alloc, table, fr, f.ty, mode);
                    }
                    return .{ .aggregate = out };
                }
                if (info == .failable) {
                    const f = info.failable;
                    const n = table.failableValueSlotCount(f);
                    const out = alloc.alloc(Value, n + 1) catch return self.failMsg("reg→value: out of memory (failable)");
                    for (0..n) |i| {
                        const fty = table.failableValueSlotType(f, i);
                        const fr = try self.readField(table, reg + fieldOffset(table, ty, @intCast(i)), fty);
                        out[i] = try self.bridgeValue(alloc, table, fr, fty, mode);
                    }
                    const er = try self.readField(table, reg + fieldOffset(table, ty, @intCast(n)), f.err);
                    out[n] = try self.bridgeValue(alloc, table, er, f.err, mode);
                    return .{ .aggregate = out };
                }
                if (info == .array) {
                    // An array is held by-address as contiguous `E` slots at
                    // stride `sizeof(E)`, a `[N:X]T`'s terminator included.
                    // Bridge each element via `regToValue` recursively (so a
                    // nested array / array-of-struct / array inside a struct all
                    // compose), producing an `.aggregate` Value whose serializer
                    // arm (`serializeAggregateValue`'s `.array` case) emits an
                    // `LLVMConstArray2`.
                    const elem_ty = info.array.element;
                    const len: usize = @intCast(info.array.storageLen());
                    const stride: Addr = @intCast(table.typeSizeBytes(elem_ty));
                    const out = alloc.alloc(Value, len) catch return self.failMsg("reg→value: out of memory (array)");
                    for (0..len) |i| {
                        const elem_addr = reg + @as(Addr, @intCast(i)) * stride;
                        const er = try self.readField(table, elem_addr, elem_ty);
                        out[i] = try self.bridgeValue(alloc, table, er, elem_ty, mode);
                    }
                    return .{ .aggregate = out };
                }
                if (info == .vector) {
                    const elem_ty = info.vector.element;
                    const len: usize = @intCast(info.vector.length);
                    const stride: Addr = @intCast(table.typeSizeBytes(elem_ty));
                    const out = alloc.alloc(Value, len) catch return self.failMsg("reg→value: out of memory (vector)");
                    for (0..len) |i| {
                        const elem_addr = reg + @as(Addr, @intCast(i)) * stride;
                        const er = try self.readField(table, elem_addr, elem_ty);
                        out[i] = try self.bridgeValue(alloc, table, er, elem_ty, mode);
                    }
                    return .{ .aggregate = out };
                }
                if (info == .optional) {
                    // A pointer-child or high-bit optional is a word and bridges
                    // through the `.word` arm; what lands here is a wide
                    // sentinel — the child value itself — or the
                    // `{ payload@0, has_value@sizeof(child) }` aggregate. The
                    // `const_null` form is a bare `null_addr` with no allocation
                    // behind it.
                    const child = info.optional.child;
                    if (optChildIsPtr(table, child))
                        return self.failMsg("reg→value: pointer optional reached the aggregate arm");
                    if (reg == null_addr) return .null_val;
                    if (table.optionalShape(child) == .slice) {
                        if (!try self.slicePresent(table, child, reg)) return .null_val;
                        return self.bridgeValue(alloc, table, reg, child, mode);
                    }
                    if (optChildIsWide(table, child)) {
                        if ((try self.machine.readWord(reg, table.pointer_size)) == null_addr) return .null_val;
                        return self.bridgeValue(alloc, table, reg, child, mode);
                    }
                    const has = (try self.machine.readWord(reg + table.typeSizeBytes(child), 1)) != 0;
                    if (!has) return .null_val;
                    // Present: bridge the payload (read from offset 0) as the child
                    // type, and present it as the `{ payload, i1=true }` LLVM-struct
                    // shape the host's optional serializer expects.
                    const payload_reg = try self.readField(table, reg, child);
                    const payload = try self.bridgeValue(alloc, table, payload_reg, child, mode);
                    const out = alloc.alloc(Value, 2) catch return self.failMsg("reg→value: out of memory (optional)");
                    out[0] = payload;
                    out[1] = .{ .boolean = true };
                    return .{ .aggregate = out };
                }
                if (info == .slice and mode == .snapshot) {
                    // `[]E` is a `{ptr, len}` fat pointer; the Value is its
                    // elements, read at stride `sizeof(E)`.
                    const elem_ty = info.slice.element;
                    const data = try self.sliceData(table, reg);
                    const len: usize = @intCast(try self.sliceLen(table, ty, reg));
                    const stride: Addr = @intCast(table.typeSizeBytes(elem_ty));
                    const out = alloc.alloc(Value, len) catch return self.failMsg("reg→value: out of memory (slice)");
                    for (0..len) |i| {
                        const er = try self.readField(table, data + @as(Addr, @intCast(i)) * stride, elem_ty);
                        out[i] = try self.bridgeValue(alloc, table, er, elem_ty, mode);
                    }
                    return .{ .aggregate = out };
                }
                if (info == .@"error") {
                    // `{ member@0, payload area@4 }`, the payload read as the
                    // member's declared payload: `{ member, payload }`, the
                    // payload `void` for a member that carries none.
                    const member: u32 = @intCast(try self.machine.readWord(reg, member_bytes));
                    const payload_ty = table.memberPayload(member);
                    const out = alloc.alloc(Value, 2) catch return self.failMsg("reg→value: out of memory (error)");
                    out[0] = .{ .int = member };
                    out[1] = if (payload_ty == .void)
                        .void_val
                    else
                        try self.bridgeValue(alloc, table, try self.readField(table, reg + member_bytes, payload_ty), payload_ty, mode);
                    return .{ .aggregate = out };
                }
                if (info == .@"enum" and info.@"enum".layout == null) {
                    // `{ tag@0, payload@tag_size }`, the payload read as the
                    // variant the tag selects: `{ tag, payload }`, the payload
                    // `void` for a variant that carries none.
                    const e = info.@"enum";
                    const tag: i64 = @bitCast(try self.readField(table, reg, e.tag_type));
                    const index = for (0..e.variants.len) |i| {
                        if (table.memberValue(ty, @intCast(i)) == tag) break i;
                    } else return self.failFmt("reg→value: tag {d} names no variant of '{s}'", .{ tag, table.typeName(ty) });
                    const payload_ty = e.variants[index].payload;
                    const out = alloc.alloc(Value, 2) catch return self.failMsg("reg→value: out of memory (enum)");
                    out[0] = .{ .int = tag };
                    out[1] = if (payload_ty == .void)
                        .void_val
                    else
                        try self.bridgeValue(alloc, table, try self.readField(table, reg + table.payloadOffset(e), payload_ty), payload_ty, mode);
                    return .{ .aggregate = out };
                }
                if (info == .@"union") {
                    // Which member is live is not in the value, so its bytes
                    // escape as they are: a member holding an address could
                    // not escape by its type, nor one the target lays out at
                    // another pointer width.
                    for (info.@"union".fields) |f| {
                        if (holdsAddress(table, f.ty))
                            return self.failFmt("escape: a '{s}' value cannot leave compile time: its member '{s}' may hold an address, and the value does not say which member is live", .{ table.typeName(ty), table.getString(f.name) });
                        if (self.target_pointer_size != table.pointer_size and followsPointerWidth(table, f.ty))
                            return self.failFmt("escape: a '{s}' value cannot leave compile time: its member '{s}' is laid out by the pointer width, which differs between the compiler and the target, and the value does not say which member is live", .{ table.typeName(ty), table.getString(f.name) });
                    }
                    const bytes = try self.machine.bytes(reg, table.typeSizeBytes(ty));
                    const out = alloc.alloc(Value, bytes.len) catch return self.failMsg("reg→value: out of memory (union)");
                    for (bytes, out) |b, *o| o.* = .{ .int = b };
                    return .{ .aggregate = out };
                }
                return self.failMsg("reg→value: aggregate shape not bridged yet");
            },
            .unsupported => return self.failMsg("reg→value: unsupported type"),
        }
    }

    // ── Escape materialization ──────────────────────────────────────────────
    //
    // A comptime result carries pointers into the runtime image, and an address
    // in comptime memory means nothing there. Each one resolves per its
    // referent (specs.md §6.9): a DECLARED global relocates in place — nothing
    // is copied, the image keeps the global's declared initializer, and the
    // referent stays as mutable as it was written — while a comptime TEMPORARY
    // materializes as an anonymous image global, one per VM object, so two
    // handles that shared an object still share one global after the escape.
    // The walk is type-directed: a referent's bytes are read by its concrete
    // layout, nested handles and interior pointers recurse through the same
    // resolution, and function references relocate to their symbols.

    /// The type an escaping pointer word points AT, or null when `ty` is not a
    /// pointer. A `?*T` is the same word with null as its absent sentinel.
    fn escapePointee(table: *const types.TypeTable, ty: TypeId) ?TypeId {
        if (ty.isBuiltin()) return null;
        return switch (table.get(ty)) {
            .pointer => |p| p.pointee,
            .optional => |o| if (!o.child.isBuiltin() and table.get(o.child) == .pointer)
                table.get(o.child).pointer.pointee
            else
                null,
            else => null,
        };
    }

    /// Resolve one escaping pointer to the symbol its referent lands on.
    fn escapePointer(self: *Vm, alloc: std.mem.Allocator, table: *const types.TypeTable, addr: Addr, pointee: TypeId) Error!Value {
        if (addr == null_addr) return .null_val;
        if (self.globalInstanceAt(addr)) |gi| {
            if (addr == gi.base) return .{ .image_ref = .{ .global = gi.gid } };
            if (buildsInPlace(self.module.?, gi.gid)) {
                if (try self.memberPath(alloc, table, gi, addr, pointee)) |path|
                    return .{ .image_ref = .{ .member = .{ .global = gi.gid, .path = path } } };
            }
            return self.failMsg("escape: the value points into a global's compile-time state, which is discarded");
        }
        return .{ .image_ref = .{ .object = try self.imageObject(alloc, table, addr, pointee) } };
    }

    /// The members leading from global instance `gi` to the `pointee` at
    /// `addr` inside it. Null when no part of type `pointee` starts there.
    fn memberPath(self: *Vm, alloc: std.mem.Allocator, table: *const types.TypeTable, gi: GlobalInstance, addr: Addr, pointee: TypeId) Error!?[]const u32 {
        const module = self.module orelse return self.failMsg("escape: a global member needs a module");
        var path = std.ArrayList(u32).empty;
        if (!try self.findMember(alloc, table, module.globals.items[gi.gid.index()].ty, gi.base, addr, pointee, &path)) return null;
        return path.toOwnedSlice(alloc) catch return self.failMsg("escape: out of memory (global member)");
    }

    /// Append to `path` the members of the `ty` value at `at` that lead to a
    /// `pointee` at `addr`, true when some do: the member whose bytes hold
    /// `addr`, else an array `addr` is just past the end of (`Value.Member`).
    fn findMember(self: *Vm, alloc: std.mem.Allocator, table: *const types.TypeTable, ty: TypeId, at: Addr, addr: Addr, pointee: TypeId, path: *std.ArrayList(u32)) Error!bool {
        if (at == addr and table.sameType(ty, pointee)) return true;
        if (ty.isBuiltin() or addr < at) return false;
        switch (table.get(ty)) {
            .@"struct" => |s| {
                for (s.fields, 0..) |f, i| {
                    const start = at + table.memberOffsetBytes(ty, @intCast(i)).?;
                    if (addr >= start and addr < start + table.typeSizeBytes(f.ty))
                        if (try self.enterMember(alloc, table, f.ty, start, @intCast(i), addr, pointee, path)) return true;
                }
                for (s.fields, 0..) |f, i| {
                    const start = at + table.memberOffsetBytes(ty, @intCast(i)).?;
                    if (addr == start + table.typeSizeBytes(f.ty))
                        if (try self.enterMember(alloc, table, f.ty, start, @intCast(i), addr, pointee, path)) return true;
                }
            },
            .array => |a| {
                const stride = table.typeSizeBytes(a.element);
                if (stride == 0) return false;
                const index = (addr - at) / stride;
                if (index < a.length)
                    return self.enterMember(alloc, table, a.element, at + index * stride, @intCast(index), addr, pointee, path);
                if (index == a.length and (addr - at) % stride == 0 and table.sameType(a.element, pointee)) {
                    path.append(alloc, @intCast(index)) catch return self.failMsg("escape: out of memory (global member)");
                    return true;
                }
            },
            // The payload, at the optional's start.
            .optional => |o| return self.enterMember(alloc, table, o.child, at, 0, addr, pointee, path),
            // The payload the tag selects, at the payload area.
            .@"enum" => |e| if (e.hasPayload() and e.layout == null) {
                const tag: i64 = @bitCast(try self.readField(table, at, e.tag_type));
                const index = for (0..e.variants.len) |i| {
                    if (table.memberValue(ty, @intCast(i)) == tag) break i;
                } else return false;
                const payload_ty = e.variants[index].payload;
                const start = at + table.payloadOffset(e);
                if (payload_ty != .void and addr >= start and addr <= start + table.typeSizeBytes(payload_ty))
                    return self.enterMember(alloc, table, payload_ty, start, @intCast(index), addr, pointee, path);
            },
            else => {},
        }
        return false;
    }

    /// `findMember` within member `index`, a `ty` at `at`.
    fn enterMember(self: *Vm, alloc: std.mem.Allocator, table: *const types.TypeTable, ty: TypeId, at: Addr, index: u32, addr: Addr, pointee: TypeId, path: *std.ArrayList(u32)) Error!bool {
        path.append(alloc, index) catch return self.failMsg("escape: out of memory (global member)");
        if (try self.findMember(alloc, table, ty, at, addr, pointee, path)) return true;
        _ = path.pop();
        return false;
    }

    /// The image object for the VM object of type `ty` at `addr`, minted once.
    /// The record is registered BEFORE its bytes are walked, so a referent that
    /// points back at itself resolves to the same object instead of recursing.
    fn imageObject(self: *Vm, alloc: std.mem.Allocator, table: *const types.TypeTable, addr: Addr, ty: TypeId) Error!*Value.ImageObject {
        if (ty == .void or ty == .unresolved)
            return self.failMsg("escape: a referent with no layout ('*void') cannot be materialized — carry the concrete type");
        if (self.image_objects.get(.{ .addr = addr, .ty = ty })) |obj| return obj;
        const obj = alloc.create(Value.ImageObject) catch return self.failMsg("escape: out of memory (image object)");
        obj.* = .{ .ty = ty };
        self.image_objects.put(.{ .addr = addr, .ty = ty }, obj) catch return self.failMsg("escape: out of memory (image object)");
        obj.value = try self.regToValue(alloc, table, try self.readField(table, addr, ty), ty);
        return obj;
    }

    /// The escape of a protocol handle. Its referent materializes by the
    /// CONCRETE type the handle carries, and its numeric word resolves to the
    /// stamped type id plus the vtable / fn-ptr symbols of the impl it was
    /// erased with. A null ctx is the absent `?P` sentinel and carries no
    /// referent at all.
    fn escapeProtocolValue(self: *Vm, alloc: std.mem.Allocator, table: *const types.TypeTable, reg: Reg, ty: TypeId) Error!Value {
        const fields = table.get(ty).@"struct".fields;
        if (fields.len < 2) return self.failMsg("escape: a protocol value carries at least its {ctx, tag} words");
        const out = alloc.alloc(Value, fields.len) catch return self.failMsg("escape: out of memory (protocol value)");
        const ctx = try self.machine.readWord(reg + fieldOffset(table, ty, 0), 8);
        if (ctx == null_addr) {
            @memset(out, .null_val);
            return .{ .aggregate = out };
        }
        const carried = TypeId.fromIndex(@intCast(try self.machine.readWord(reg + fieldOffset(table, ty, 1), 8)));
        out[0] = try self.escapePointer(alloc, table, ctx, carried);

        out[1] = .{ .type_tag = carried };
        for (fields[2..], 2..) |f, i| {
            const word = try self.machine.readWord(reg + fieldOffset(table, ty, @intCast(i)), 8);
            // The vtable slot holds a declared global's instance; every other
            // trailing slot of an erased value is one method's fn pointer.
            out[i] = if (std.mem.eql(u8, table.getString(f.name), "vtable"))
                try self.escapePointer(alloc, table, word, .void)
            else if (funcRefToId(word)) |fid|
                .{ .func_ref = fid }
            else
                .null_val;
        }
        return .{ .aggregate = out };
    }

    /// Whether a `ty` value's layout follows the pointer width: it holds a
    /// `usize` or `isize` at some depth.
    fn followsPointerWidth(table: *const types.TypeTable, ty: TypeId) bool {
        if (ty == .usize or ty == .isize) return true;
        if (ty.isBuiltin()) return false;
        return switch (table.get(ty)) {
            .usize, .isize => true,
            .@"struct" => |s| for (s.fields) |f| {
                if (followsPointerWidth(table, f.ty)) break true;
            } else false,
            .@"union" => |u| for (u.fields) |f| {
                if (followsPointerWidth(table, f.ty)) break true;
            } else false,
            .@"enum" => |e| followsPointerWidth(table, e.tag_type) or for (e.variants) |v| {
                if (followsPointerWidth(table, v.payload)) break true;
            } else false,
            .@"error" => |e| for (e.tags) |m| {
                if (followsPointerWidth(table, table.memberPayload(m))) break true;
            } else false,
            .array => |a| followsPointerWidth(table, a.element),
            .vector => |v| followsPointerWidth(table, v.element),
            .optional => |o| followsPointerWidth(table, o.child),
            .failable => |f| followsPointerWidth(table, f.value) or followsPointerWidth(table, f.err),
            else => false,
        };
    }

    /// Whether a `ty` value holds a compile-time address or function
    /// reference: a word that means something in the image only when it
    /// escapes by its type.
    fn holdsAddress(table: *const types.TypeTable, ty: TypeId) bool {
        if (ty == .string or ty == .string_z or ty == .any) return true;
        if (ty.isBuiltin()) return false;
        return switch (table.get(ty)) {
            .pointer, .many_pointer, .slice, .function, .closure => true,
            .@"struct" => |s| for (s.fields) |f| {
                if (holdsAddress(table, f.ty)) break true;
            } else false,
            .@"union" => |u| for (u.fields) |f| {
                if (holdsAddress(table, f.ty)) break true;
            } else false,
            .@"enum" => |e| for (e.variants) |v| {
                if (holdsAddress(table, v.payload)) break true;
            } else false,
            .@"error" => |e| for (e.tags) |m| {
                if (holdsAddress(table, table.memberPayload(m))) break true;
            } else false,
            .array => |a| holdsAddress(table, a.element),
            .optional => |o| holdsAddress(table, o.child),
            .failable => |f| holdsAddress(table, f.value) or holdsAddress(table, f.err),
            else => false,
        };
    }

    /// How a value of type `ty` is held: a register word (scalar, pointer,
    /// func-ref, enum tag, payload-free error channel, pointer-child or
    /// high-bit optional) or by-address in comptime memory (struct, union,
    /// array, vector, tuple, slice, string, `{fnPtr, env}` closure, `any`,
    /// payload enum, payload-carrying error channel, any other optional).
    /// Everything else — `void`, `noreturn`, `unresolved` — is `.unsupported`.
    const Kind = enum { word, aggregate, unsupported };

    fn kindOf(table: *const types.TypeTable, ty: TypeId) Kind {
        if (table.integerLayout(ty) != null) return .word;
        switch (ty) {
            .bool, .f32, .f64 => return .word,
            // A comptime `Type` value is an 8-byte handle (a `TypeId` in a word) —
            // distinct from the 16-byte boxed `.any`. It rides as a word.
            .type_value => return .word,
            .any => return .aggregate, // boxed { type_tag, value } (16B), by-address
            else => {},
        }
        return switch (table.get(ty)) {
            .pointer, .many_pointer, .function => .word,
            // A payload-free enum's word IS its tag; a payload-carrying enum is a
            // `{ tag@0, payload@tag_size }` value held by-address (like
            // a struct) — same as the `enum_init` write path.
            .@"enum" => |e| if (e.hasPayload()) .aggregate else .word,
            // A payload-free channel is its u32 member word. A channel whose
            // members carry payloads is `{ member@0, payload area@4 }`, the
            // backend's layout.
            .@"error" => if (table.isPayloadCarryingChannel(ty)) .aggregate else .word,
            .@"struct", .@"union", .array, .vector, .slice, .failable, .closure => .aggregate,
            // `?T`: a one-word sentinel child is null-as-0 and a high-bit
            // optional is its storage word (word); else `{T, i1}` by-address.
            .optional => |o| if (optChildIsPtr(table, o.child) or table.optionalShape(o.child) == .high_bit) .word else .aggregate,
            else => .unsupported,
        };
    }

    /// A function value (func-ref) is encoded in a register as `FuncId.index() + 1`
    /// so that 0 is reserved for the NULL function pointer (a `FuncId` of 0 is a
    /// real function and must stay distinguishable from null). `funcRefWord` encodes;
    /// `funcRefToId` decodes (returns null for the 0/null word).
    fn funcRefWord(fid: inst_mod.FuncId) Reg {
        return @as(Reg, fid.index()) + 1;
    }
    fn funcRefToId(word: Reg) ?inst_mod.FuncId {
        if (word == null_addr) return null;
        return inst_mod.FuncId.fromIndex(@intCast(word - 1));
    }

    /// Is `ty` a function value type — a function type directly, or a pointer to
    /// one? Such a word holds an encoded func-ref (see `funcRefWord`), not a raw int.
    fn isFuncRefType(table: *const types.TypeTable, ty: TypeId) bool {
        if (ty.isBuiltin()) return false;
        return switch (table.get(ty)) {
            .function => true,
            .pointer => |p| !p.pointee.isBuiltin() and table.get(p.pointee) == .function,
            else => false,
        };
    }

    /// A pointer-shaped (word) type — picks the `void*`-ABI extern-return trampoline
    /// (`callPtrRet`) over the `i64`-ABI one. Any `pointer` / `many_pointer` /
    /// `function`; a non-pointer optional folds to its child word.
    fn isPointerish(table: *const types.TypeTable, ty: TypeId) bool {
        if (ty.isBuiltin()) return false;
        return switch (table.get(ty)) {
            .pointer, .many_pointer, .function => true,
            .optional => |o| optChildIsPtr(table, o.child),
            else => false,
        };
    }

    /// A sentinel `?T` that fits ONE pointer word rides as a bare pointer
    /// (null == 0), not a `{T, i1}` aggregate; a wider one stays by-address.
    fn optChildIsPtr(table: *const types.TypeTable, child: TypeId) bool {
        return table.optionalShape(child) == .pointer_word and table.typeSizeBytes(child) == table.pointer_size;
    }

    /// A sentinel `?T` WIDER than a pointer word — a closure, a protocol
    /// handle. Its leading pointer word is the null state, so there is
    /// no flag byte to write and the value passes through wrap/unwrap unchanged.
    fn optChildIsWide(table: *const types.TypeTable, child: TypeId) bool {
        return table.optionalShape(child) == .pointer_word and table.typeSizeBytes(child) > table.pointer_size;
    }

    /// The child of `ty` when `ty` is a `.slice` optional.
    fn sliceChild(table: *const types.TypeTable, ty: TypeId) ?TypeId {
        if (ty.isBuiltin()) return null;
        const info = table.get(ty);
        if (info != .optional or table.optionalShape(info.optional.child) != .slice) return null;
        return info.optional.child;
    }

    /// Whether the `.slice` optional over `child` at `addr` is present: its
    /// pointer is non-null, or its length has its high bit clear.
    fn slicePresent(self: *Vm, table: *const types.TypeTable, child: TypeId, addr: Addr) Error!bool {
        if ((try self.machine.readWord(addr, table.pointer_size)) != null_addr) return true;
        const lw = table.lenWordOf(child).?;
        return (try self.machine.readWord(addr + lw.offset, lw.byteWidth())) & table.optionalNullLen(child) == 0;
    }

    /// Write the null of the `.slice` optional over `child` at `addr`.
    fn writeSliceNull(self: *Vm, table: *const types.TypeTable, child: TypeId, addr: Addr) Error!void {
        try self.machine.writeWord(addr, table.pointer_size, null_addr);
        const lw = table.lenWordOf(child).?;
        try self.machine.writeWord(addr + lw.offset, lw.byteWidth(), table.optionalNullLen(child));
    }

    /// Write the null of each `.slice` and `.high_bit` optional in the zeroed
    /// `ty` storage at `addr`, at any depth of fields and elements, which
    /// makes it the default value of `ty` as far as presence goes.
    fn writeOptionalNulls(self: *Vm, table: *const types.TypeTable, ty: TypeId, addr: Addr) Error!void {
        if (!table.defaultIsNonZero(ty) or ty.isBuiltin()) return;
        switch (table.get(ty)) {
            .optional => |o| switch (table.optionalShape(o.child)) {
                .slice => try self.writeSliceNull(table, o.child, addr),
                .high_bit => try self.machine.writeWord(addr, table.typeSizeBytes(ty), table.optionalNullWord(o.child)),
                .flag, .pointer_word => {},
            },
            .@"struct" => |st| for (st.fields, 0..) |f, i| {
                try self.writeOptionalNulls(table, f.ty, addr + fieldOffset(table, ty, @intCast(i)));
            },
            .array => |a| {
                const stride: Addr = @intCast(table.typeSizeBytes(a.element));
                for (0..a.length) |i| try self.writeOptionalNulls(table, a.element, addr + @as(Addr, @intCast(i)) * stride);
            },
            else => {},
        }
    }

    /// The child of `ty` when `ty` is a `.high_bit` optional.
    fn highBitChild(table: *const types.TypeTable, ty: TypeId) ?TypeId {
        if (ty.isBuiltin()) return null;
        const info = table.get(ty);
        if (info != .optional or table.optionalShape(info.optional.child) != .high_bit) return null;
        return info.optional.child;
    }

    /// Does an optional value `v` of type `opt_ty` hold a value? A pointer optional
    /// is present iff non-null; a high-bit optional iff its high bit is clear;
    /// a wide sentinel iff its leading pointer word is non-null;
    /// a `{T,i1}` optional is none when `v` is `null_addr` (the `const_null`
    /// form) else its flag byte (at offset `sizeof(child)`) is set.
    fn optHas(self: *Vm, table: *const types.TypeTable, opt_ty: TypeId, v: Reg) Error!bool {
        const child = table.get(opt_ty).optional.child;
        if (optChildIsPtr(table, child)) return v != null_addr;
        if (table.optionalShape(child) == .high_bit) return v & table.optionalNullWord(child) == 0;
        if (v == null_addr) return false;
        if (table.optionalShape(child) == .slice) return self.slicePresent(table, child, v);
        if (optChildIsWide(table, child)) return (try self.machine.readWord(v, table.pointer_size)) != null_addr;
        return (try self.machine.readWord(v + table.typeSizeBytes(child), 1)) != 0;
    }

    /// The payload of a present optional `v` over `child`.
    fn optPayload(self: *Vm, table: *const types.TypeTable, child: TypeId, v: Reg) Error!Reg {
        return switch (table.optionalShape(child)) {
            .pointer_word, .slice => v,
            .high_bit => normalizeWord(table, child, v),
            .flag => self.readField(table, v, child),
        };
    }

    /// The bytes of a channel's u32 member word. A payload-carrying channel's
    /// payload area follows it.
    const member_bytes: Addr = 4;

    /// The member word of `v`, a `ty` value: read from the head of a
    /// payload-carrying channel, else `v` itself.
    fn memberWord(self: *Vm, table: *const types.TypeTable, ty: TypeId, v: Reg) Error!Reg {
        if (!table.isPayloadCarryingChannel(ty)) return v;
        return self.machine.readWord(v, member_bytes);
    }

    /// A new payload-carrying channel `ty` carrying `member` over a zeroed
    /// payload area.
    fn channelOf(self: *Vm, table: *const types.TypeTable, ty: TypeId, member: Reg) Error!Addr {
        const addr = self.machine.allocBytes(table.typeSizeBytes(ty), table.typeAlignBytes(ty));
        try self.machine.writeWord(addr, member_bytes, member);
        return addr;
    }

    /// `v`, a `from` value, as the payload-carrying channel `to`: its member
    /// word and the payload bytes both channels reserve.
    fn channelRetype(self: *Vm, table: *const types.TypeTable, v: Reg, from: TypeId, to: TypeId) Error!Addr {
        const addr = try self.channelOf(table, to, try self.memberWord(table, from, v));
        const n = @min(table.channelPayloadBytes(from), table.channelPayloadBytes(to));
        if (n > 0) @memcpy(try self.machine.bytes(addr + member_bytes, n), try self.machine.bytes(v + member_bytes, n));
        return addr;
    }

    /// Read a value of type `ty` from comptime address `addr`: a scalar reads its
    /// bytes; an aggregate value IS its address (it lives inline at `addr`).
    /// Float registers hold f64 bits; f32 memory holds IEEE-754 single bits.
    fn readField(self: *Vm, table: *const types.TypeTable, addr: Addr, ty: TypeId) Error!Reg {
        if (ty == .f32) {
            const bits: u32 = @truncate(try self.machine.readWord(addr, 4));
            const f: f32 = @bitCast(bits);
            return @bitCast(@as(f64, f));
        }
        return switch (kindOf(table, ty)) {
            .word => {
                const raw = try self.machine.readWord(addr, table.typeSizeBytes(ty));
                return normalizeWord(table, ty, raw);
            },
            .aggregate => addr,
            .unsupported => {
                self.detail = "comptime VM: value type not yet supported on comptime memory (slice/optional/enum/array/etc.)";
                return error.Unsupported;
            },
        };
    }

    /// Load a value of type `ty` from memory at `addr`. An aggregate is copied into
    /// the instruction's slot, so a later store to `addr` leaves the loaded value
    /// unchanged.
    fn loadValue(self: *Vm, table: *const types.TypeTable, addr: Addr, ty: TypeId, frame: *Frame, ref: usize) Error!Reg {
        try self.touch(addr, table.typeSizeBytes(ty), .read);
        if (kindOf(table, ty) != .aggregate) return self.readField(table, addr, ty);
        const n = table.typeSizeBytes(ty);
        const dest = self.slotFor(table, frame, ref, ty);
        @memcpy(try self.machine.bytes(dest, n), try self.machine.bytes(addr, n));
        return dest;
    }

    /// Store `val`, a `ty`, through pointer `ptr`.
    fn storeAt(self: *Vm, table: *const types.TypeTable, ptr: Addr, ty: TypeId, val: Reg) Error!void {
        try self.touch(ptr, table.typeSizeBytes(ty), .write);
        try self.writeField(table, ptr, ty, val);
    }

    /// Copy aggregate value `val` of type `ty` into `dest`; a `null_addr` value
    /// copies as the zero aggregate.
    fn copyAggregate(self: *Vm, table: *const types.TypeTable, val: Reg, ty: TypeId, dest: Addr) Error!Addr {
        if (val != dest) try self.writeField(table, dest, ty, val);
        return dest;
    }

    /// The memory the instruction at `ref` copies its aggregate `ty` value into: the
    /// slot its register holds from an earlier execution in `frame`, else a returned
    /// frame's spare slot, else fresh memory.
    fn slotFor(self: *Vm, table: *const types.TypeTable, frame: *Frame, ref: usize, ty: TypeId) Addr {
        const held = frame.get(ref);
        if (held != null_addr) return held;
        const spare = if (self.spare_slots.getPtr(ty)) |slots| slots.pop() else null;
        const slot = spare orelse self.machine.allocBytes(table.typeSizeBytes(ty), table.typeAlignBytes(ty));
        self.live_slots.append(self.gpa, .{ .addr = slot, .ty = ty }) catch @panic("comptime VM: out of memory (live slots)");
        return slot;
    }

    /// Hand the slots a returning frame took, those past `base`, to later frames.
    fn spareSlots(self: *Vm, base: usize) void {
        for (self.live_slots.items[base..]) |slot| {
            const gop = self.spare_slots.getOrPut(self.gpa, slot.ty) catch @panic("comptime VM: out of memory (spare slots)");
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            gop.value_ptr.append(self.gpa, slot.addr) catch @panic("comptime VM: out of memory (spare slots)");
        }
        self.live_slots.shrinkRetainingCapacity(base);
    }

    /// Write register word `val` (of type `ty`) to comptime address `addr`: a scalar
    /// writes its bytes; an aggregate copies `sizeof(ty)` bytes from `val` (its
    /// source address) into `addr`. A `null_addr` aggregate source is the
    /// null/none sentinel (a non-pointer `?T` set to `null`, an empty slice/string,
    /// …): there is no source object to copy, so the destination is ZEROED — the
    /// all-zero representation IS none / `{ptr:0,len:0}` (flag byte 0 → not present).
    fn writeField(self: *Vm, table: *const types.TypeTable, addr: Addr, ty: TypeId, val: Reg) Error!void {
        // `f32`: the register holds f64 bits (see `readField`); narrow to a 4-byte
        // IEEE-754 single for storage (`@floatCast`).
        if (ty == .f32) {
            const f: f32 = @floatCast(@as(f64, @bitCast(val)));
            const bits: u32 = @bitCast(f);
            return self.machine.writeWord(addr, 4, bits);
        }
        switch (kindOf(table, ty)) {
            .word => {
                // The spare storage bits of a narrow integer or tag word are
                // clear, as in the compiled image, so a `.high_bit` optional
                // over a narrow integer reads present.
                const word = if (table.wordLayout(ty)) |layout| layout.storageWord(val) else val;
                try self.machine.writeWord(addr, table.typeSizeBytes(ty), word);
            },
            .aggregate => {
                const n = table.typeSizeBytes(ty);
                if (n == 0) return;
                if (val == null_addr) {
                    @memset(try self.machine.bytes(addr, n), 0);
                    if (sliceChild(table, ty)) |child| try self.writeSliceNull(table, child, addr);
                } else {
                    @memcpy(try self.machine.bytes(addr, n), try self.machine.bytes(val, n));
                }
            },
            .unsupported => {
                self.detail = "comptime VM: value type not yet supported on comptime memory (slice/optional/enum/array/etc.)";
                return error.Unsupported;
            },
        }
    }

    /// The byte offset of struct field `idx`, computed the same way
    /// `TypeTable.typeSizeBytes` lays a struct out (each field aligned to its own
    /// alignment, in declaration order) — so init/get/gep agree, and the layout
    /// matches the table's size computation. A string/slice is a `{ptr@0, len@8}`
    /// fat pointer (the `makeSlice` layout), accessed by field 0 (ptr) / 1 (len).
    fn fieldOffset(table: *const types.TypeTable, sty: TypeId, idx: u32) Addr {
        // string/slice `{ptr@0, len@8}`, the boxed Any `{type_tag@0, value@8}` and
        // a closure `{fnPtr@0, env@8}` share the same two-8-byte-field layout.
        if (sty == .any) return if (idx == 0) 0 else 8;
        switch (table.get(sty)) {
            .slice, .closure => return if (idx == 0) 0 else 8,
            .array => |a| return @as(Addr, idx) * table.typeSizeBytes(a.element),
            .vector => |v| return @as(Addr, idx) * table.typeSizeBytes(v.element),
            .optional => |o| return if (idx == 0) 0 else table.typeSizeBytes(o.child),
            .failable => |f| {
                const n = table.failableValueSlotCount(f);
                var off: usize = 0;
                var i: usize = 0;
                while (i < n + 1) : (i += 1) {
                    const fty = if (i < n) table.failableValueSlotType(f, i) else f.err;
                    off = std.mem.alignForward(usize, off, table.typeAlignBytes(fty));
                    if (i == idx) return @intCast(off);
                    off += table.typeSizeBytes(fty);
                }
                return @intCast(off);
            },
            else => {},
        }
        const fields = structFields(table, sty);
        var off: usize = 0;
        for (fields, 0..) |f, i| {
            off = std.mem.alignForward(usize, off, table.typeAlignBytes(f.ty));
            if (i == idx) return @intCast(off);
            off += table.typeSizeBytes(f.ty);
        }
        return @intCast(off);
    }

    /// The fields a field access reads offsets from. A type that STATES its
    /// backing shape — an open set's `{tag, payload}` — is accessed through that
    /// shape, the same one the backend lowers it as, so both worlds put the tag and
    /// the payload at the same offsets.
    fn structFields(table: *const types.TypeTable, sty: TypeId) []const types.TypeInfo.StructInfo.Field {
        const info = table.get(sty);
        if (info == .@"enum") {
            if (info.@"enum".layout) |bt| return table.get(bt).@"struct".fields;
        }
        return info.@"struct".fields;
    }

    /// The struct type a `FieldAccess` operates on: the explicit `base_type` when
    /// lowering set it, else the base operand's Ref type — dereferenced when the
    /// base is a POINTER (`struct_gep` on an `alloca` result is `*S` → `S`).
    fn aggType(self: *Vm, table: *const types.TypeTable, fa: inst_mod.FieldAccess, ref_types: []const TypeId) Error!TypeId {
        // The explicit `base_type` when lowering set it, else the base operand's
        // Ref type. Either way, deref ONE pointer level when the result is a
        // pointer-to-struct: a `struct_gep`/`struct_get` on a `*Struct` receiver
        // (e.g. `list.field` where `list: *List`) computes the field offset on the
        // POINTEE struct, with the base register already holding the pointer
        // address. Lowering sets `base_type = *Struct` on the write/lvalue path.
        const raw = fa.base_type orelse (try self.refTy(ref_types, fa.base));
        if (!raw.isBuiltin() and table.get(raw) == .pointer) return table.get(raw).pointer.pointee;
        return raw;
    }

    /// Where the members of union or payload enum `ty` start in its value: a
    /// union's at its own address, a payload enum's in its payload area.
    fn memberAreaOffset(self: *Vm, table: *const types.TypeTable, ty: TypeId) Error!Addr {
        if (!ty.isBuiltin()) switch (table.get(ty)) {
            .@"union" => return 0,
            .@"enum" => |e| {
                if (e.layout != null) return self.failMsg("comptime VM: a payload member of an enum with a stated layout not yet ported (layout differs)");
                return table.payloadOffset(e);
            },
            else => {},
        };
        return self.failMsg("comptime VM: a member access on a value that is neither a union nor a payload enum");
    }

    fn pointeeOf(table: *const types.TypeTable, ty: TypeId) TypeId {
        if (!ty.isBuiltin()) {
            const info = table.get(ty);
            if (info == .pointer) return info.pointer.pointee;
            if (info == .many_pointer) return info.many_pointer.element;
        }
        return ty;
    }

    /// Address of element `idx_word` in `base`: `data + idx * elem_size`, where
    /// `data` is `base` itself for a directly-addressable base (`array` / `pointer`
    /// / `many_pointer`) or the loaded `.ptr` field for a fat-pointer base
    /// (`slice` / `string`).
    fn elemAddr(self: *Vm, table: *const types.TypeTable, base_ty: TypeId, base: Reg, idx_word: Reg, elem_size: usize) Error!Addr {
        const data: Addr = blk: {
            break :blk switch (table.get(base_ty)) {
                .array, .vector, .pointer, .many_pointer => base,
                .slice => try self.machine.readWord(base, table.pointer_size),
                else => {
                    self.detail = "comptime VM: indexing a non-array/pointer/slice base";
                    return error.Unsupported;
                },
            };
        };
        const idx: u64 = @bitCast(idx_word); // non-negative comptime index
        return data +% idx *% @as(u64, @intCast(elem_size));
    }

    /// `List(T)`'s layout: `items: []T` then `cap` lead its fields.
    fn isListShape(table: *const types.TypeTable, fields: []const types.TypeInfo.StructInfo.Field) bool {
        return fields.len >= 2 and
            std.mem.eql(u8, table.getString(fields[0].name), "items") and table.sliceInfoOf(fields[0].ty) != null and
            std.mem.eql(u8, table.getString(fields[1].name), "cap");
    }

    /// The evaluation's `@BuildOptions` instance: materialized from the build
    /// config's snapshot on first use, one per evaluation.
    pub fn buildOptionsAddr(self: *Vm) Error!Addr {
        if (self.build_options_addr) |a| return a;
        const table = try self.requireTable();
        const bc = self.build_config orelse
            return self.failMsg("comptime buildOptions: no build config threaded into the VM");
        if (bc.options_ty == .unresolved)
            return self.failMsg("comptime buildOptions: '@BuildOptions' is not declared (import modules/build.sx)");
        const addr = try self.instantiate(table, bc.options_ty);
        try self.overlayValue(table, bc.options_ty, bc.snapshot(), addr);
        self.build_options_addr = addr;
        return addr;
    }

    /// A `ty` the compiler instantiates itself, in fresh comptime memory: its
    /// fields hold their defaults (`Module.instance_defaults`).
    fn instantiate(self: *Vm, table: *const types.TypeTable, ty: TypeId) Error!Addr {
        const module = self.module orelse return self.failMsg("comptime VM: an instance needs a module");
        const default = module.instance_defaults.get(ty) orelse
            return self.failFmt("comptime VM: the default of '{s}' is not a constant", .{table.typeName(ty)});
        const addr = self.machine.allocBytes(table.typeSizeBytes(ty), table.typeAlignBytes(ty));
        try self.layoutConst(table, default, ty, addr);
        return addr;
    }

    /// Write the snapshot `value` of a `ty` over the instance at `addr`. A
    /// part the snapshot does not carry (`.undef`) keeps what the instance
    /// holds there.
    fn overlayValue(self: *Vm, table: *const types.TypeTable, ty: TypeId, value: Value, addr: Addr) Error!void {
        if (value == .undef) return;
        const info: ?types.TypeInfo = if (ty.isBuiltin()) null else table.get(ty);
        const fields = if (info != null and info.? == .@"struct" and value == .aggregate) info.?.@"struct".fields else {
            try self.writeField(table, addr, ty, try self.materializeValue(table, ty, value));
            return;
        };
        const items = value.aggregate;
        if (items.len != fields.len)
            return self.failFmt("materialize: '{s}' has {d} fields, value carries {d}", .{ table.typeName(ty), fields.len, items.len });
        for (fields, items, 0..) |f, item, i| {
            try self.overlayValue(table, f.ty, item, addr + fieldOffset(table, ty, @intCast(i)));
        }
        // A List's backing holds exactly its live elements, so its `cap` is
        // their count: a spare cap would let the next append skip the realloc
        // and write past the backing.
        if (isListShape(table, fields)) {
            const n = try self.sliceLen(table, fields[0].ty, addr + fieldOffset(table, ty, 0));
            try self.writeField(table, addr + fieldOffset(table, ty, 1), fields[1].ty, n);
        }
    }

    /// Write a host `Value` of type `ty` into fresh comptime memory and return its
    /// register word: the scalar bits for a word type, the object's address for an
    /// aggregate. The inverse of `regToValue` for the shapes a snapshot carries —
    /// words, strings, slices, arrays, structs and optionals; `.undef` is
    /// zero-filled.
    pub fn materializeValue(self: *Vm, table: *const types.TypeTable, ty: TypeId, value: Value) Error!Reg {
        switch (kindOf(table, ty)) {
            .word => return switch (value) {
                .int => |v| normalizeWord(table, ty, @bitCast(v)),
                .float => |f| @bitCast(f),
                .boolean => |b| @intFromBool(b),
                .type_tag => |t| @as(Reg, t.index()),
                .func_ref => |fid| funcRefWord(fid),
                .null_val, .undef => null_addr,
                else => self.failFmt("materialize: a '{s}' word cannot carry that value", .{table.typeName(ty)}),
            },
            .aggregate => {
                if (value == .undef) {
                    const addr = self.machine.allocBytes(table.typeSizeBytes(ty), 8);
                    try self.writeOptionalNulls(table, ty, addr);
                    return addr;
                }
                if (ty == .string) {
                    if (value != .string) return self.failMsg("materialize: a string field expects a string value");
                    return self.makeStringValue(table, value.string);
                }
                const info = table.get(ty);
                if (info == .optional) {
                    // The forms `bridgeValue` gives an aggregate optional:
                    // `.null_val`, a wide sentinel's child value, or the
                    // `{ payload, true }` of a flagged one.
                    const child = info.optional.child;
                    if (value == .null_val) {
                        const addr = self.machine.allocBytes(table.typeSizeBytes(ty), 8);
                        try self.writeOptionalNulls(table, ty, addr);
                        return addr;
                    }
                    if (optChildIsWide(table, child) or table.optionalShape(child) == .slice) return self.materializeValue(table, child, value);
                    if (value != .aggregate or value.aggregate.len != 2)
                        return self.failFmt("materialize: a '{s}' expects null or a payload and its flag", .{table.typeName(ty)});
                    const addr = self.machine.allocBytes(table.typeSizeBytes(ty), 8);
                    try self.writeField(table, addr, child, try self.materializeValue(table, child, value.aggregate[0]));
                    try self.machine.writeWord(addr + table.typeSizeBytes(child), 1, 1);
                    return addr;
                }
                const items = if (value == .aggregate) value.aggregate else return self.failFmt("materialize: a '{s}' expects an aggregate value", .{table.typeName(ty)});
                if (info == .slice) {
                    const elem_ty = info.slice.element;
                    const stride = table.typeSizeBytes(elem_ty);
                    const data: Addr = if (items.len == 0) null_addr else self.machine.allocBytes(items.len * stride, 8);
                    for (items, 0..) |item, i| {
                        try self.writeField(table, data + @as(Addr, @intCast(i * stride)), elem_ty, try self.materializeValue(table, elem_ty, item));
                    }
                    return self.makeSlice(table, ty, data, items.len);
                }
                if (info == .array) {
                    const elem_ty = info.array.element;
                    const stride = table.typeSizeBytes(elem_ty);
                    if (items.len != @as(usize, @intCast(info.array.storageLen())))
                        return self.failMsg("materialize: array value length differs from the type's");
                    const addr = self.machine.allocBytes(table.typeSizeBytes(ty), 8);
                    for (items, 0..) |item, i| {
                        try self.writeField(table, addr + @as(Addr, @intCast(i * stride)), elem_ty, try self.materializeValue(table, elem_ty, item));
                    }
                    return addr;
                }
                if (info == .vector) {
                    const elem_ty = info.vector.element;
                    const stride = table.typeSizeBytes(elem_ty);
                    if (items.len != @as(usize, @intCast(info.vector.length)))
                        return self.failMsg("materialize: vector value length differs from the type's");
                    const addr = self.machine.allocBytes(table.typeSizeBytes(ty), table.typeAlignBytes(ty));
                    for (items, 0..) |item, i| {
                        try self.writeField(table, addr + @as(Addr, @intCast(i * stride)), elem_ty, try self.materializeValue(table, elem_ty, item));
                    }
                    return addr;
                }
                if (info == .@"struct") {
                    const addr = self.machine.allocBytes(table.typeSizeBytes(ty), 8);
                    try self.overlayValue(table, ty, value, addr);
                    return addr;
                }
                return self.failFmt("materialize: '{s}' is not a shape a snapshot carries", .{table.typeName(ty)});
            },
            .unsupported => return self.failFmt("materialize: unsupported type '{s}'", .{table.typeName(ty)}),
        }
    }

    /// Materialize `text` into comptime memory as a `string` VALUE — NUL-terminated
    /// bytes + a `{ptr, len}` fat pointer (len excludes the NUL). Shared by
    /// `text_of` and `@typeInfo`'s variant/field-name construction.
    fn makeStringValue(self: *Vm, table: *const types.TypeTable, text: []const u8) Error!Reg {
        const data = self.machine.allocBytes(text.len + 1, 1); // +1: NUL (zero-init)
        if (text.len > 0) @memcpy(try self.machine.bytes(data, text.len), text);
        return try self.makeSlice(table, .string, data, text.len);
    }

    /// Build a `{ptr, Len}` fat pointer (slice/string value) in comptime memory and
    /// return its address. `ptr` is `pointer_size` bytes at offset 0; `fat_ty`
    /// places and sizes the length word within the 16-byte header. A length
    /// that does not fit `fat_ty`'s length word is an error.
    fn makeSlice(self: *Vm, table: *const types.TypeTable, fat_ty: TypeId, data: Addr, len: u64) Error!Addr {
        if (!table.lenFitsWord(table.lenTypeOf(fat_ty), len))
            return self.failFmt("comptime VM: slice length {d} does not fit the destination length word", .{len});
        const lw = table.lenWordOf(fat_ty).?;
        const fp = self.machine.allocBytes(16, 8);
        try self.machine.writeWord(fp, table.pointer_size, data);
        try self.machine.writeWord(fp + lw.offset, lw.byteWidth(), len);
        return fp;
    }

    /// Read the `.len` field of a fat-pointer value at `base`. `fat_ty` places
    /// and sizes the length word: `string` and `[]T` carry an `i64`, a
    /// `@Slice(T, Len)` carries a `Len`. A sub-byte `Len` occupies only its
    /// low bits of the byte it shares with padding.
    fn sliceLen(self: *Vm, table: *const types.TypeTable, fat_ty: TypeId, base: Addr) Error!u64 {
        const lw = table.lenWordOf(fat_ty).?;
        const raw = try self.machine.readWord(base + lw.offset, lw.byteWidth());
        if (lw.bits >= 64) return raw;
        return raw & ((@as(u64, 1) << @intCast(lw.bits)) - 1);
    }

    /// Read the `.ptr` field (`pointer_size` @ offset 0) of a fat-pointer at `base`.
    fn sliceData(self: *Vm, table: *const types.TypeTable, base: Addr) Error!Addr {
        return self.machine.readWord(base, table.pointer_size);
    }

    /// A `List(string)` the compiler instantiates, holding `items`: its Addr
    /// (the VM's aggregate value IS its address). `list_ty` is the result type
    /// of the calling primitive (`@cObjectPaths`, `@linkLibraries`,
    /// `@buildFlags`).
    fn makeStringList(self: *Vm, table: *const types.TypeTable, list_ty: TypeId, items: []const []const u8) Error!Reg {
        if (list_ty.isBuiltin() or table.get(list_ty) != .@"struct" or !isListShape(table, table.get(list_ty).@"struct".fields))
            return self.failMsg("comptime List builder: result type is not a List struct");
        const str_size = table.typeSizeBytes(.string);
        // The backing holds exactly the live elements, so `cap` is their count.
        const backing: Addr = if (items.len == 0) null_addr else self.machine.allocBytes(items.len * str_size, 8);
        for (items, 0..) |s, i| {
            try self.writeField(table, backing + i * str_size, .string, try self.makeStringValue(table, s));
        }
        const addr = try self.instantiate(table, list_ty);
        const n: Reg = @bitCast(@as(i64, @intCast(items.len)));
        const items_off = addr + fieldOffset(table, list_ty, 0);
        try self.machine.writeWord(items_off, table.pointer_size, backing);
        try self.machine.writeWord(items_off + table.pointer_size, 8, n);
        try self.writeField(table, addr + fieldOffset(table, list_ty, 1), table.memberType(list_ty, 1).?, n);
        return addr;
    }

    /// Read a `string` argument (a `{ptr, len}` fat pointer at `val`) as a host
    /// `[]const u8`. The bytes are a VIEW into comptime memory (Addr is a real host
    /// pointer over a stable arena), valid for the duration of the call.
    fn readStringArg(self: *Vm, table: *const types.TypeTable, val: Reg) Error![]const u8 {
        const len: usize = @intCast(try self.sliceLen(table, .string, val));
        if (len == 0) return "";
        return try self.machine.bytes(try self.sliceData(table, val), len);
    }

    /// Read a `List(string)` aggregate (at `addr`) into a host `[][]const u8` —
    /// the inverse of `makeStringList`. Element string bytes are VIEWS into comptime
    /// memory (stable arena); the outer array is gpa-allocated (freed at
    /// `Vm.deinit`). Used by the `@link` primitive to read its List args.
    fn readStringList(self: *Vm, table: *const types.TypeTable, list_ty: TypeId, addr: Addr) Error![]const []const u8 {
        if (list_ty.isBuiltin() or table.get(list_ty) != .@"struct")
            return self.failMsg("comptime List reader: arg type is not a List struct");
        // `items` is a `[]string` fat pointer at field 0: ptr at offset 0, len
        // at offset `pointer_size` (there is no separate `len` field now).
        const items_off = addr + fieldOffset(table, list_ty, 0);
        const items_ptr = try self.machine.readWord(items_off, table.pointer_size);
        const len: usize = @intCast(try self.machine.readWord(items_off + table.pointer_size, 8));
        const str_size = table.typeSizeBytes(.string);
        const out = self.gpa.alloc([]const u8, len) catch return self.failMsg("comptime List reader: out of memory");
        var i: usize = 0;
        while (i < len) : (i += 1) {
            out[i] = try self.readStringArg(table, items_ptr + i * str_size);
        }
        return out;
    }
};
