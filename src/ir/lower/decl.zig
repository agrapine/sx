const std = @import("std");
const builtin = @import("builtin");
const heap = @import("../../heap.zig");
const lower_cpu = @import("cpu.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const mod_mod = @import("../module.zig");
const type_bridge = @import("../type_bridge.zig");
const unescape = @import("../../unescape.zig");
const errors = @import("../../errors.zig");
const program_index_mod = @import("../program_index.zig");
const resolver_mod = @import("../resolver.zig");
const imports = @import("../../imports.zig");
const intrinsics = @import("../intrinsics.zig");
const ProgramIndex = program_index_mod.ProgramIndex;
const GlobalInfo = program_index_mod.GlobalInfo;
const ModuleConstInfo = program_index_mod.ModuleConstInfo;
const TypeResolver = @import("../type_resolver.zig").TypeResolver;
const CallResolver = @import("../calls.zig").CallResolver;
const ProtocolResolver = @import("../protocols.zig").ProtocolResolver;
const ErrorFlow = @import("../error_flow.zig").ErrorFlow;
const semantic_diagnostics = @import("../semantic_diagnostics.zig");
const source_site = @import("../../source_site.zig");
const contracts = @import("../../contracts.zig");
const runtime_bindings = @import("../runtime_bindings.zig");
const cpu_features = @import("../../cpu_features.zig");

const TypeId = types.TypeId;
const StringId = types.StringId;
const Ref = inst_mod.Ref;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;
const Module = mod_mod.Module;

const lower = @import("../lower.zig");
const lower_returns = @import("returns.zig");
const generics_mod = @import("../generics.zig");
const lower_generic = @import("generic.zig");
const lower_bound = @import("bound.zig");
const Lowering = lower.Lowering;
const Scope = lower.Scope;
const SelectedConst = Lowering.SelectedConst;
const FnBodyReentry = Lowering.FnBodyReentry;
const hasComptimeParams = Lowering.hasComptimeParams;
const isPlainFreeFn = Lowering.isPlainFreeFn;
const topLevelTypeDecl = Lowering.topLevelTypeDecl;
const isFloat = Lowering.isFloat;
const isPackFn = Lowering.isPackFn;

/// Reject infinitely-sized types: a nominal aggregate (struct / enum-with-payload
/// / union) that contains ITSELF — or a mutual peer — BY VALUE has no finite
/// layout, and would otherwise infinite-recurse `typeSizeBytes` into a stack
/// overflow. Walk the by-VALUE containment graph (a pointer / slice / optional
/// payload is finite-size and breaks the cycle, so `*Self` recursion is fine);
/// on a back-edge, emit a loud diagnostic and POISON the offending field to
/// `.unresolved`, breaking the cycle so later sizing can't crash before the
/// build halts on the error. Covers both source decls and comptime-constructed
/// (`declare`/`define`) types.
pub fn checkInfiniteSize(self: *Lowering) void {
    const n = self.module.types.infos.items.len;
    if (n == 0) return;
    const color = self.alloc.alloc(u8, n) catch return; // 0=white 1=gray 2=black
    defer self.alloc.free(color);
    @memset(color, 0);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (color[i] == 0) self.dfsByValueCycle(TypeId.fromIndex(@intCast(i)), color);
    }
}

pub fn dfsByValueCycle(self: *Lowering, tid: TypeId, color: []u8) void {
    const idx = tid.index();
    if (idx >= color.len) return;
    color[idx] = 1; // gray (on the current containment path)
    var k: usize = 0;
    while (byValueMemberType(&self.module.types, tid, k)) |mt| : (k += 1) {
        if (!isByValueAggregate(&self.module.types, mt)) continue; // pointer/slice/etc. break the cycle
        const fidx = mt.index();
        if (fidx >= color.len) continue;
        if (color[fidx] == 1) {
            // Back-edge: `mt` is on the current path → infinitely sized.
            self.diagInfiniteSize(mt);
            self.poisonAggregateField(tid, k);
        } else if (color[fidx] == 0) {
            self.dfsByValueCycle(mt, color);
        }
    }
    color[idx] = 2; // black (fully explored)
}

/// The type of by-value member `k` of a nominal aggregate — a struct or union
/// field, an enum variant's payload — or null past the last member and for
/// any other type.
fn byValueMemberType(table: *const types.TypeTable, tid: TypeId, k: usize) ?TypeId {
    if (tid.isBuiltin()) return null;
    return switch (table.get(tid)) {
        .@"struct" => |s| if (k < s.fields.len) s.fields[k].ty else null,
        .@"union" => |u| if (k < u.fields.len) u.fields[k].ty else null,
        .@"enum" => |e| if (k < e.variants.len) e.variants[k].payload else null,
        else => null,
    };
}

/// True iff a field of type `ty` contributes its FULL size by value (a nominal
/// aggregate), so a cycle through it is infinite. Pointers / slices / optionals /
/// functions are finite-size and break the cycle.
fn isByValueAggregate(table: *const types.TypeTable, ty: TypeId) bool {
    if (ty.isBuiltin()) return false;
    return switch (table.get(ty)) {
        .@"struct", .@"union" => true,
        .@"enum" => |e| e.hasPayload(),
        else => false,
    };
}

/// Break a by-value cycle: replace field `k` of nominal `tid` with `.unresolved`.
/// The name + nominal id are untouched, so the intern key is stable
/// (`updatePreservingKey`). The diagnostic is the user-facing signal; this just
/// stops `typeSizeBytes` recursing before the build halts on the error.
pub fn poisonAggregateField(self: *Lowering, tid: TypeId, k: usize) void {
    const table = &self.module.types;
    const info = table.get(tid);
    var new_info = info;
    if (info == .@"enum") {
        const nv = self.alloc.dupe(types.TypeInfo.EnumInfo.Variant, info.@"enum".variants) catch return;
        if (k >= nv.len) return;
        nv[k].payload = .unresolved;
        new_info.@"enum".variants = nv;
        table.updatePreservingKey(tid, new_info);
        return;
    }
    const src_fields = switch (info) {
        .@"struct" => |s| s.fields,
        .@"union" => |u| u.fields,
        else => return,
    };
    const nf = self.alloc.dupe(types.TypeInfo.StructInfo.Field, src_fields) catch return;
    if (k >= nf.len) return;
    nf[k].ty = .unresolved;
    switch (new_info) {
        .@"struct" => |*s| s.fields = nf,
        .@"union" => |*u| u.fields = nf,
        else => return,
    }
    table.updatePreservingKey(tid, new_info);
}

pub fn diagInfiniteSize(self: *Lowering, ty: TypeId) void {
    if (self.diagnostics) |d| {
        const nm = self.formatTypeName(ty);
        d.addFmt(.err, null, "type '{s}' is infinitely sized (it contains itself by value); use a pointer ('*{s}') to break the cycle", .{ nm, nm });
    }
}

/// Names that must keep external LLVM linkage because the OS loader (not
/// sx code) is the caller. Without this they'd default to internal and
/// either DCE away or stay hidden from the dynamic symbol table.
/// Anything starting with `Java_` is a JNI native method that Android's
/// runtime resolves by name mangling — same rule.
/// True when `fd` declares a `-> Type` return — the signal that a non-generic
/// call to it (`E :: f(...)`) should be comptime-evaluated to mint a type.
/// Matches a bare `Type` type-expr return only.
pub fn fnReturnsTypeValue(fd: *const ast.FnDecl) bool {
    const rt = fd.return_type orelse return false;
    return isTypeKeyword(rt);
}

fn isTypeKeyword(node: *const Node) bool {
    return node.data == .type_expr and node.data.type_expr.namesKind();
}

/// True when `tid` transitively carries the `.unresolved` sentinel through any
/// COMPOSITE shape — tuple fields, array/slice/vector/many-pointer elements,
/// optional child, pointer pointee, function/closure params + return, the
/// value and error of a failable, the elements of a pack. A tuple
/// ALIAS must never register such a type: the sentinel would reach LLVM
/// emission and panic the tripwire (`Tuple(a: [2][zz]i64)` hides
/// the sentinel one composite deep, where a tuple-only recursion waves it
/// through). Nominal aggregates
/// (struct/union/enum) are terminal: their fields are validated at their own
/// registration, and not recursing through them keeps self-referential shapes
/// (`next: *Node` cycles) from looping this walk.
pub fn typeCarriesUnresolved(table: *const types.TypeTable, tid: TypeId) bool {
    if (tid == .unresolved) return true;
    if (tid.isBuiltin()) return false;
    return switch (table.get(tid)) {
        .@"struct" => |s| blk: {
            if (!std.mem.eql(u8, table.getString(s.name), "__anon")) break :blk false;
            for (s.fields) |f| if (typeCarriesUnresolved(table, f.ty)) break :blk true;
            break :blk false;
        },
        .array => |a| typeCarriesUnresolved(table, a.element),
        .slice => |s| typeCarriesUnresolved(table, s.element),
        .vector => |v| typeCarriesUnresolved(table, v.element),
        .many_pointer => |m| typeCarriesUnresolved(table, m.element),
        .pointer => |p| typeCarriesUnresolved(table, p.pointee),
        .optional => |o| typeCarriesUnresolved(table, o.child),
        .function => |f| blk: {
            for (f.params) |p| if (typeCarriesUnresolved(table, p)) break :blk true;
            break :blk typeCarriesUnresolved(table, f.ret);
        },
        .closure => |c| blk: {
            for (c.params) |p| if (typeCarriesUnresolved(table, p)) break :blk true;
            break :blk typeCarriesUnresolved(table, c.ret);
        },
        .failable => |f| typeCarriesUnresolved(table, f.value) or typeCarriesUnresolved(table, f.err),
        .pack => |p| blk: {
            for (p.elements) |e| if (typeCarriesUnresolved(table, e)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn isExportedEntryName(name: []const u8) bool {
    return std.mem.eql(u8, name, "main") or
        std.mem.eql(u8, name, "JNI_OnLoad") or
        std.mem.startsWith(u8, name, "Java_");
}

/// Like `isExportedEntryName`, except in test mode (`sx test`) a user file's
/// `main` is NOT an OS entry point — only `modules/test_runner.sx`'s `main` is.
fn isExportedEntryFunc(self: *const Lowering, fd: *const ast.FnDecl, name: []const u8) bool {
    if (std.mem.eql(u8, name, "main") and self.isTestMode()) {
        return self.isTestRunnerFn(fd);
    }
    return isExportedEntryName(name);
}

/// True when `fd` is a user-authored `main` in a test build, which must not
/// collide with `test_runner.sx`'s entry point `"main"`.
fn isShadowedUserMain(self: *const Lowering, fd: *const ast.FnDecl, name: []const u8) bool {
    return self.isTestMode() and std.mem.eql(u8, name, "main") and !self.isTestRunnerFn(fd);
}

const default_build_pipeline = "defaultPipeline";

/// The stdlib build driver (`library/modules/build.sx`) is a root of a
/// compilation that drives a build: the build invokes it post-codegen when no
/// `@run @onBuild(...)` override exists, but nothing need call it from sx — so
/// lazy lowering can leave it a bodiless `declare` stub the VM can't run.
fn isBuildRoot(self: *const Lowering, name: []const u8) bool {
    return self.drives_build and std.mem.eql(u8, name, default_build_pipeline);
}

const lower_stack_size: usize = if (@sizeOf(usize) >= 8) 256 * 1024 * 1024 else 64 * 1024 * 1024;

/// Lower all top-level declarations from a root node.
/// Pass 1: Scan all declarations (register ASTs, types, extern stubs).
/// Pass 2: Lower only `main` (everything else is lowered lazily on demand).
pub fn lowerRoot(self: *Lowering, root: *Node) void {
    if (builtin.single_threaded) {
        lowerRootInner(self, root);
    } else {
        const handoff = heap.ownsThread();
        const thread = std.Thread.spawn(.{ .stack_size = lower_stack_size }, lowerRootOnThread, .{ self, root, handoff }) catch |err| {
            if (self.diagnostics) |d| {
                d.addFmt(.err, null, "cannot start the lowering thread: {s}", .{@errorName(err)});
                return;
            }
            std.debug.panic("cannot start the lowering thread: {s}", .{@errorName(err)});
        };
        thread.join();
        if (handoff) heap.adoptThread();
    }
}

fn lowerRootOnThread(self: *Lowering, root: *Node, handoff: bool) void {
    if (handoff) heap.adoptThread();
    lowerRootInner(self, root);
}

fn lowerRootInner(self: *Lowering, root: *Node) void {
    const source_decls = switch (root.data) {
        .root => |r| r.decls,
        else => return,
    };
    self.installRecovery();
    // Pass 0: pre-scan for `Context :: struct {...}`. If the program
    // imports `std.sx` it has Context, and every default-conv sx
    // function gets the implicit `__sx_ctx` param. Otherwise the
    // implicit-ctx machinery stays fully disabled — programs that
    // call only libc directly keep their bare C ABI. A taken branch can
    // still bring Context in, so expansion settles the answer again.
    self.adoptContextMode(source_decls);
    // Pass 0a: fold every module-scope `inline if` / `inline for` and splice
    // the selected group at the driver's own place, minting the pre-lowering
    // facts (module scope, import graph, raw decls, DeclIds) that were built
    // before a branch was selected. From here on `decls` IS the program's
    // declaration list — the root carries it too, so every later consumer
    // (extern-ref validation, C-import collection) sees the expanded program.
    const expanded = self.expandModuleDrivers(source_decls);
    root.data.root.decls = expanded;
    self.adoptContextMode(expanded);
    const active_test_decls = self.collectActiveTests(expanded);
    const scope_decls = ast.scopeDeclarations(self.alloc, expanded) catch @panic("out of memory");
    const decls = if (active_test_decls.len > 0) blk: {
        const combined = self.alloc.alloc(*const Node, scope_decls.len + active_test_decls.len) catch @panic("out of memory");
        @memcpy(combined[0..scope_decls.len], scope_decls);
        @memcpy(combined[scope_decls.len..], active_test_decls);
        break :blk combined;
    } else scope_decls;
    // Pass 0b: collect every `@context.extend` declaration program-wide into
    // ProgramIndex (sorted, validated). Runs UNCONDITIONALLY — in a
    // no-context build the declarations are inert but the collected list
    // still powers the registered-field diagnostic.
    self.collectContextExtensions(decls);
    // Pass 1: scan — register all function ASTs, struct types, extern stubs
    self.scanDecls(decls);
    // Pass 1a: admit open-set members. Every declaration is registered by now, so
    // a member declared before its set still finds it, and every member has the
    // layout the admission checks measure.
    admitOpenVariants(self, decls);
    lower_cpu.refuseCpuEnableMethods(self, decls);
    // Pass 1a': assemble the program Context — append the collected
    // `@context.extend` fields to the registered Context struct. Must run
    // after `scanDecls` (every named type an extension can reference is
    // registered) and before `emitDefaultContextGlobal` / any body lowering
    // (both consume the assembled layout via findByName("Context")).
    self.assembleContext();
    // A Context STRUCTURAL error (field-name collision / missing default /
    // unresolvable field type) poisons every downstream `context.field`
    // access — halt here so the primary diagnostics stand alone instead of
    // cascading a field-not-found per use site. `core.zig` gates on
    // `hasErrors()` right after `lowerRoot` either way.
    if (self.context_structural_error) return;
    // The default context holds its fields by value: a `name := value;` field
    // typed from the assembled context has its type before the global is
    // emitted.
    _ = self.typeWaitingFields();
    // Pass 1b: emit the process-wide default Context global, statically
    // initialised to a SystemAllocator-backed Allocator value. Used by FFI
    // wrappers and by the interp's `callWithDefaultContext` entry.
    // Only fires when the program imports `std.sx` (so Context +
    // Allocator + SystemAllocator are all registered).
    self.emitDefaultContextGlobal();
    initializeContextReaders(self);
    self.refuseUnexplainedFields();
    if (self.untyped_field_refused) return;
    // Pass 1d: converge inferred (`bare !`) error sets across the whole
    // program. Runs before body lowering so `lowerTry`'s
    // named-caller widening sees each bare-`!` callee's converged set; also
    // emits the empty-inferred warning.
    self.convergeInferredErrorSets();
    // Pass 1d': converge inferred (`bare !`) error sets per closure/fn-type
    // SHAPE. Runs after the name-keyed pass so a
    // closure's `try named_fn()` edge resolves against the converged
    // top-level sets; before body lowering so `try slot(x)` widening sees
    // the full per-shape union.
    self.convergeClosureShapeSets();
    // Pass 1e: error-flow checks (value-slot liveness + cleanup-body
    // absorption) over the main file's functions. Runs after
    // the error-set convergence passes (so failable callees resolve) and
    // before body lowering — purely a diagnostic pass; `core.zig` halts on
    // any error before codegen.
    self.errorFlow().checkErrorFlow(decls);
    // Pass 1f: reject identifiers used in a type position that name no
    // declared type / primitive / in-scope generic param.
    // Runs after scanning (so every real type name is registered) and
    // before body lowering, so the diagnostic halts via `core.zig`
    // `hasErrors()` before the empty-struct stub can reach codegen. Owned by
    // `semantic_diagnostics.UnknownTypeChecker`; built only when
    // diagnostics are active, querying ProgramIndex + TypeResolver.
    if (self.diagnostics) |diags| {
        var binding_namespaces = ast.DeclLists.init(self.alloc);
        defer binding_namespaces.deinit();
        var checked_binding_decls = std.AutoHashMap(*const Node, void).init(self.alloc);
        defer checked_binding_decls.deinit();
        var local_values = std.ArrayList([]const u8).empty;
        defer local_values.deinit(self.alloc);
        const checker = semantic_diagnostics.UnknownTypeChecker{
            .alloc = self.alloc,
            .diagnostics = diags,
            .types = &self.module.types,
            .index = &self.program_index,
            .main_file = self.main_file,
            .binding_namespaces = &binding_namespaces,
            .checked_binding_decls = &checked_binding_decls,
            .local_values = &local_values,
            .lowering = self,
        };
        checker.run(expanded);
        if (active_test_decls.len > 0) checker.run(active_test_decls);
    }
    // Pass 1f': defer source-site indexing until a site consumer queries it.
    if (self.alloc.create(source_site.SiteIndex)) |p| {
        p.* = source_site.initDeferred(self.alloc, expanded, .{
            .stdlib_roots = self.stdlib_paths,
            .main_dir = self.mainDir(),
            .main_file = self.main_file,
        });
        self.site_index = p;
    } else |_| {}
    // Pass 1g: reject infinitely-sized types — a nominal aggregate that contains
    // ITSELF (or a mutual peer) BY VALUE has no finite layout and would otherwise
    // infinite-loop `typeSizeBytes` into a stack overflow during body lowering.
    // Runs after every type is registered (source AND comptime-constructed) and
    // before body lowering, which is the first consumer of type sizes.
    self.checkInfiniteSize();
    // Pass 1h: settle every inferred return a declaration left unsettled, now
    // that every declaration, global type and source site is registered.
    settleInferredReturns(self);
    // Pass 2: lower main (and comptime side-effects)
    self.lowerMainAndComptime(decls);
    // Pass 2a: lower active `@test(...)` bodies, emit their thunks, and
    // populate the `@tests()` table.
    self.lowerTests();
    // Pass 2b: lower a build's root (`isBuildRoot`). It sits in the
    // flat-imported `modules/build.sx`, so NOT in the main `decls` above.
    if (self.drives_build) self.lazyLowerFunction(default_build_pipeline);
    // Pass 2c: lower each function a static initializer names.
    lowerStaticFnRefs(self);
    // Pass 3: lower deferred functions (anyToString etc.) now that all types are registered
    self.lowerDeferredTypeFns();
    // Pass 4: target-specific entry-point sanity checks
    self.checkRequiredEntryPoints();
    // Pass 4a: validate the signatures of the entry points the OS calls.
    self.validateMainSignature();
    self.validateJniOnLoadSignature();
    // Pass 4b: eagerly lower bodied methods on sx-defined `@ObjcClass`
    // declarations. The Obj-C runtime calls these via IMP pointers
    // registered there — no sx-side call path drives lazy
    // lowering, so we trigger it here. Mirrors the JNI eager-lower
    // pattern in Pass 5.
    self.lowerObjcDefinedClassMethods();
    // Pass 5: synthesize JNI-mangled exports for sx-defined `@JniClass`
    // bodied methods. Android's JNI runtime resolves `private native
    // sx_<m>(...)` declared in the bundled classes.dex by looking up the symbol
    // `Java_<pkg-mangled>_<Class>_sx_1<m-mangled>` in the loaded .so. Each
    // bodied method becomes an exported C-ABI fn with that name; the
    // JNIEnv* / jobject params are prepended, then the user-declared params
    // (with type-erased pointers since JNI doesn't carry sx-side types across
    // the binding).
    self.synthesizeJniClassStubs();
    // Pass 5a: converge the program's open sets, then freeze them — number
    // every member, write each set's type-id table, and emit its dispatch
    // bodies. Runs after every body is lowered — an arm's implementation
    // monomorphized here can still enlarge a set, so the pass is a fixpoint —
    // and before codegen, which reads the frozen layout.
    self.convergeOpenSets();
    // Pass 5b: write the rows of every conformance table a runtime `is` or a
    // re-erasure asked for. Runs after every body is lowered — a
    // monomorphization here can still register an impl or mint a type — so the
    // rows cover the whole program and answer over program-unique pairs.
    self.fillConformanceTables();
    // Pass 6: any impl block STILL unregistered has an unresolvable head or
    // types — every registration opportunity has run. Silence here let a
    // dead impl degrade its consumers.
    self.protocolResolver().diagnoseUnregisteredImpls(decls);
    // CP coverage lock: every generic instance carries both a template and an
    // author stamp (body-author ≡ layout-author by construction).
    self.assertInstanceMapsCoincide();
    self.recordInstanceDefaults();
    self.emitLiteralLocalHelps();
    lower_cpu.reportUnprovenCpu(self);
}

/// The entry-point signature gate. `main` takes no parameters and returns
/// void (`()` / `-> ()` / `-> void`), an integer (POSIX exit code, truncated
/// to u8), a pure failable `-> !` / `-> !Named` (the error tag rides the
/// single return register), or a value-carrying `-> (int, !)` whose lone value
/// slot is an integer — the entry-point wrapper maps that slot to the exit
/// code. Any other shape (`-> string`, `-> f64`, a non-failable tuple, a
/// multi-value failable, …) is a clean diagnostic rather than a silent
/// miscompile.
pub fn validateMainSignature(self: *Lowering) void {
    if (self.isTestMode()) return;
    const fd = self.program_index.lookup(.function, "main") orelse return;

    if (fd.params.len != 0) {
        if (self.diagnostics) |diags| {
            diags.addFmt(.err, fd.params[0].name_span, "main: parameters must be empty; return type must be void, an integer, or `!`", .{});
        }
        return;
    }

    const rt = self.resolveReturnType(fd);
    // Single-slot returns the JIT's `() -> i32` ABI handles directly:
    //   void / integer, and a pure failable `-> !` (a bare u32 error tag).
    if (rt == .void or self.isIntEx(rt)) return;
    if (self.errorChannelOf(rt)) |chan| {
        if (rt == chan) {
            // pure `-> !` / `-> !Named`. On a hosted target the emitted
            // entry-point wrapper (emit_llvm `emitFailableMainRet`) calls
            // `sx_trace_report_unhandled` on an escaping error, so the AOT path
            // must auto-link the trace runtime even when the body emits no
            // other push/clear.
            if (reportsUnhandledError(self)) self.needs_trace_runtime = true;
            return;
        }
        // `-> (T, !)` — value-carrying failable. Accepted only for a single
        // **integer** value slot (`{int, error}`): the wrapper extracts
        // the value + tag from the returned tuple, exits `value as u8` on
        // success / reports + exits 1 on error. Multi-value `-> (T1, T2, !)`
        // or a non-integer value slot stays rejected — there's no single
        // integer exit code to map it to.
        const ti = self.module.types.get(rt);
        if (ti == .failable and self.module.types.failableValueSlotCount(ti.failable) == 1 and
            self.isIntEx(self.module.types.failableValueSlotType(ti.failable, 0)))
        {
            if (reportsUnhandledError(self)) self.needs_trace_runtime = true;
            return;
        }
        if (self.diagnostics) |diags| {
            diags.addFmt(.err, if (fd.return_type) |rtn| rtn.span else null, "a value-carrying failable `main` must be `-> (int, !)` (one integer value slot); got '{s}'. Use `-> !` (no value), `-> (int, !)`, or a non-failable integer return", .{self.formatTypeName(rt)});
        }
        return;
    }

    if (self.diagnostics) |diags| {
        diags.addFmt(.err, if (fd.return_type) |rtn| rtn.span else null, "main: return type must be void, an integer, or `!`; got '{s}'", .{self.formatTypeName(rt)});
    }
}

/// A failable `main` reports an escaping error through the trace runtime,
/// except on a freestanding target (`.none`, `.sox`, `.uefi`), which has no
/// such runtime.
fn reportsUnhandledError(self: *Lowering) bool {
    const tc = self.target_config orelse return true;
    return !tc.isFreestanding();
}

/// The JVM calls `JNI_OnLoad(JavaVM*, void*) -> jint`, and the class binding
/// emitted at its entry reads the JavaVM from its first parameter.
pub fn validateJniOnLoadSignature(self: *Lowering) void {
    const fd = self.program_index.lookup(.function, "JNI_OnLoad") orelse return;
    const takes_two_pointers = fd.params.len == 2 and for (fd.params) |p| {
        const ty = self.resolveType(p.type_expr);
        if (ty.isBuiltin() or self.module.types.get(ty) != .pointer) break false;
    } else true;
    if (takes_two_pointers and self.resolveReturnType(fd) == .i32) return;
    if (self.diagnostics) |diags| {
        diags.addFmt(.err, fd.name_span, "JNI_OnLoad: the JVM calls it as `(vm: *void, reserved: *void) -> i32`", .{});
    }
}

// Path-sensitive error-flow diagnostics (Pass 1e) live in
// `error_flow.zig` (`ErrorFlow`, a `*Lowering` facade). `lowerRoot` calls
// `self.errorFlow().checkErrorFlow(decls)`.

/// On Android, the OS loads the .so via a Java-side Activity declared
/// with `main = true @JniClass("...")`. The Java class drives the
/// lifecycle (onCreate / onPause / etc.) and sx provides the native
/// delegates bound via JNI name mangling. Without a `main = true` decl
/// there's no entry point — the .so would load but Android has nothing
/// to call into.
pub fn checkRequiredEntryPoints(self: *Lowering) void {
    const tc = self.target_config orelse return;
    if (!tc.isAndroid()) return;

    var it = self.program_index.iterator(.runtime_class);
    while (it.next()) |entry| {
        const fcd = entry.value;
        if (fcd.is_main and !fcd.is_extern and fcd.runtime == .jni_class) return;
    }

    if (self.diagnostics) |diags| {
        diags.addFmt(.err, null, "target is Android but no `main = true` Activity declared. " ++
            "The OS launches a Java-side Activity that delegates lifecycle " ++
            "callbacks into sx — declare one like:\n\n" ++
            "    Bundle :: @JniClass(\"android/os/Bundle\") @extern() {{ }}\n\n" ++
            "    MyApp :: main = true @JniClass(\"co/example/MyApp\") {{\n" ++
            "        onCreate :: (self: *Self, b: *Bundle) {{ /* ... */ }}\n" ++
            "    }}", .{});
    }
}

/// Inject the target facts from target_config into comptime_constants.
/// `@host` is a compiler fact, so it exists whether or not the program declares
/// the enums its os / arch fields are variants of: with `std/target.sx` in the
/// program they carry the tag of `target.OperatingSystem` /
/// `target.Architecture` (a runtime read yields that constant); without it they
/// carry the target's variant NAME, which is all a module-scope
/// `inline if @host.os == .windows` needs — and every low-level backend
/// selecting its platform arm depends on exactly that, since importing
/// `target.sx` from inside the arm it selects would be circular.
pub fn injectComptimeConstants(self: *Lowering) void {
    const tc = self.target_config orelse return;

    const os_variant: []const u8 = if (tc.isWasm())
        "wasm"
    else if (tc.isWindows())
        "windows"
    else if (tc.isAndroid())
        "android"
    else if (tc.isLinux())
        "linux"
    else if (tc.isIOS())
        "ios"
    else if (tc.isMacOS())
        "macos"
    else if (tc.isSox())
        "sox"
    else if (tc.isNone())
        "none"
    else if (tc.isUefi())
        "uefi"
    else
        "unknown";

    const arch_variant: []const u8 = if (tc.isWasm32())
        "wasm32"
    else if (tc.isWasm64())
        "wasm64"
    else if (tc.isAarch64())
        "aarch64"
    else if (tc.isX86_64())
        "x86_64"
    else
        "unknown";

    const ptr_size: i64 = if (tc.isWasm32()) 4 else 8;

    const fields = self.alloc.alloc(Lowering.ComptimeValue.Field, 8) catch return;
    fields[0] = .{ .name = "os", .value = targetEnumValue(self, "OperatingSystem", os_variant) };
    fields[1] = .{ .name = "arch", .value = targetEnumValue(self, "Architecture", arch_variant) };
    fields[2] = .{ .name = "pointerSize", .value = .{ .int_val = ptr_size } };
    fields[3] = .{ .name = "isSimulator", .value = .{ .bool_val = tc.isIOSSimulator() } };
    fields[4] = .{ .name = "errorTraces", .value = .{ .bool_val = self.tracesEnabled() } };
    fields[5] = .{ .name = "isTest", .value = .{ .bool_val = tc.is_test } };
    fields[6] = .{ .name = "safety", .value = .{ .bool_val = tc.opt_level == .none or tc.opt_level == .less } };
    fields[7] = .{ .name = "cpu", .value = cpuFeaturesValue(self, tc) orelse return };
    self.comptime_constants.put("@host", .{ .struct_val = fields }) catch {};
}

/// `@host.cpu`: per architecture, each feature that the baseline subtarget
/// enables is true. Each feature of another architecture is false.
fn cpuFeaturesValue(self: *Lowering, tc: anytype) ?Lowering.ComptimeValue {
    const Field = Lowering.ComptimeValue.Field;
    const arch_names = [_][]const u8{ "x86", "aarch64", "wasm" };
    const target_arch = lower_cpu.targetArch(tc);
    const arch_fields = self.alloc.alloc(Field, arch_names.len) catch return null;
    inline for (arch_names, 0..) |arch_name, ai| {
        const arch: cpu_features.Arch = @field(cpu_features.Arch, arch_name);
        var count: usize = 0;
        for (cpu_features.features) |f| {
            if (f.arch == arch) count += 1;
        }
        const names = self.alloc.alloc([*:0]const u8, count) catch return null;
        const enabled = self.alloc.alloc(?bool, count) catch return null;
        const feats = self.alloc.alloc(Field, count) catch return null;
        var i: usize = 0;
        for (cpu_features.features) |f| {
            if (f.arch != arch) continue;
            names[i] = f.llvm_name.ptr;
            i += 1;
        }
        if (target_arch == arch) tc.baselineHasFeatures(names, enabled) else @memset(enabled, false);
        i = 0;
        for (cpu_features.features, 0..) |f, index| {
            if (f.arch != arch) continue;
            const on = enabled[i] orelse false;
            feats[i] = .{ .name = f.sx_name, .value = .{ .bool_val = on } };
            if (on) self.module.cpu_baseline.set(index);
            i += 1;
        }
        arch_fields[ai] = .{ .name = arch_name, .value = .{ .struct_val = feats } };
    }
    return .{ .struct_val = arch_fields };
}

fn targetEnumValue(self: *Lowering, enum_name: []const u8, variant: []const u8) Lowering.ComptimeValue {
    const enum_ty = registerHostEnum(self, enum_name) orelse
        return .{ .target_variant = .{ .enum_name = enum_name, .variant = variant } };
    const variants = self.module.types.get(enum_ty).@"enum".variants;
    return .{ .enum_tag = .{ .ty = enum_ty, .tag = self.findVariantIndex(variants, variant).? } };
}

/// Register the `name` enum declared in target.sx's `target` scope and return
/// its type. The scope is selected by the `@host` contract's module, so a
/// program's own enum of that name is never taken. Null when target.sx is not
/// in the program.
fn registerHostEnum(self: *Lowering, name: []const u8) ?TypeId {
    const table = self.program_index.decl_table orelse return null;
    const host = contracts.find("@host").?;
    for (table.environments.items) |env| {
        if (env.scope_path.len != 1 or !std.mem.eql(u8, env.scope_path[0], "target")) continue;
        if (!contracts.declaredIn(self.alloc, host, env.source, self.stdlib_paths)) continue;
        const id = env.names.get(name) orelse return null;
        const raw = table.get(id).ref orelse return null;
        const ref = imports.innerDeclRef(raw) orelse raw;
        if (ref != .enum_decl) return null;
        self.setAuthorContext(id);
        self.registerEnumDecl(ref.enum_decl);
        return self.module.types.type_decl_tids.get(@ptrCast(ref.enum_decl));
    }
    return null;
}

pub fn findVariantIndex(self: *Lowering, variants: []const types.TypeInfo.EnumInfo.Variant, name: []const u8) ?u32 {
    const name_id = self.module.types.internString(name);
    for (variants, 0..) |v, i| {
        if (v.name == name_id) return @intCast(i);
    }
    return null;
}

/// Lower functions that were deferred because they use type-category matching.
/// At this point, main is fully lowered and all types are in the TypeTable.
pub fn lowerDeferredTypeFns(self: *Lowering) void {
    if (self.deferred_type_fns.items.len == 0) return;
    self.processing_deferred = true;
    for (self.deferred_type_fns.items) |name| {
        self.lazyLowerFunction(name);
    }
    self.processing_deferred = false;
}

/// Lower a list of top-level declarations (used by irComptimeEval — non-lazy path).
pub fn lowerDecls(self: *Lowering, authored: []const *const Node) void {
    var namespaces = ast.DeclLists.init(self.alloc);
    defer namespaces.deinit();
    lowerDeclsIn(self, authored, &namespaces);
}

fn lowerDeclsIn(self: *Lowering, authored: []const *const Node, namespaces: *ast.DeclLists) void {
    const decls = ast.scopeDeclarations(self.alloc, authored) catch @panic("out of memory");
    defer self.alloc.free(decls);
    for (decls) |decl| {
        self.setDeclarationContext(decl);
        const is_imported = if (self.main_file) |mf|
            (if (decl.source_file) |sf| !std.mem.eql(u8, sf, mf) else false)
        else
            false;
        switch (decl.data) {
            .fn_decl => |fd| {
                const name = self.atScopedName(&decl.data.fn_decl) orelse fd.name;
                self.program_index.registerFunction(name, &decl.data.fn_decl, self.functionEnvironment(&decl.data.fn_decl));
                self.lowerFunction(&fd, name, is_imported);
            },
            .const_decl => |cd| {
                if (cd.value.data == .fn_decl) {
                    self.program_index.registerFunction(cd.name, &cd.value.data.fn_decl, self.functionEnvironment(&cd.value.data.fn_decl));
                    self.lowerFunction(&cd.value.data.fn_decl, cd.name, is_imported);
                } else if (cd.value.data == .struct_decl) {
                    self.registerStructDecl(&cd.value.data.struct_decl, decl.source_file);
                } else if (cd.value.data == .enum_decl) {
                    self.registerEnumDecl(&cd.value.data.enum_decl);
                } else if (cd.value.data == .union_decl) {
                    self.registerUnionDecl(&cd.value.data.union_decl);
                } else if (cd.value.data == .comptime_expr) {
                    self.lowerComptimeGlobal(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), &decl.data.const_decl);
                }
            },
            .comptime_expr => |ct| {
                self.lowerComptimeSideEffect(ct.expr);
            },
            .struct_decl => {
                self.registerStructDecl(&decl.data.struct_decl, decl.source_file);
            },
            .enum_decl => {
                self.registerEnumDecl(&decl.data.enum_decl);
            },
            .union_decl => {
                self.registerUnionDecl(&decl.data.union_decl);
            },
            .error_set_decl => {
                self.registerErrorSetDecl(decl);
            },
            .protocol_decl => {
                self.registerProtocolDecl(&decl.data.protocol_decl);
            },
            .open_set_decl => {
                self.registerOpenSetDecl(&decl.data.open_set_decl, decl);
            },
            .impl_block => {
                self.protocolResolver().registerImplBlock(&decl.data.impl_block, decl);
            },
            .spread_decl => {},
            .runtime_class_decl => {
                self.registerRuntimeClassDecl(&decl.data.runtime_class_decl);
            },
            .namespace_decl => |*ns| {
                self.registerNamespacedRuntimeClasses(ns);
                if (self.main_file != null and namespaces.enter(ns.decls)) {
                    lowerDeclsIn(self, ns.decls, namespaces);
                }
            },
            else => {},
        }
    }
}

/// Admit every `V :: @OpenVariant(P)` declaration into its set, after every
/// declaration in this list is registered: a member may be written before the set
/// it joins, and its own layout has to exist before it can be measured.
fn admitOpenVariants(self: *Lowering, decls: []const *const Node) void {
    // Every declaration is registered, so a generic member's head that still
    // reaches no set never will.
    self.reportUnreachedGenericHeads();
    var namespaces = ast.DeclLists.init(self.alloc);
    defer namespaces.deinit();
    var seen = std.AutoHashMap(*const Node, void).init(self.alloc);
    defer seen.deinit();
    admitOpenVariantsIn(self, decls, &namespaces, &seen);
    self.open_set_decls_admitted = true;
}

fn admitOpenVariantsIn(
    self: *Lowering,
    decls: []const *const Node,
    namespaces: *ast.DeclLists,
    seen: *std.AutoHashMap(*const Node, void),
) void {
    for (decls) |decl| {
        switch (decl.data) {
            .struct_decl => |sd| {
                if (sd.open_variant_of == null) continue;
                // A generic member is measured per instantiation, at the
                // instantiation site — the template itself has no layout.
                if (sd.type_params.len > 0) continue;
                if ((seen.getOrPut(decl) catch @panic("out of memory")).found_existing) continue;
                self.setDeclarationContext(decl);
                const ty = self.resolveName(sd.name);
                if (ty == .unresolved) continue;
                self.admitOpenVariant(&decl.data.struct_decl, ty, decl.span);
            },
            .const_decl => |cd| {
                if (cd.value.data != .struct_decl) continue;
                const sd = cd.value.data.struct_decl;
                if (sd.open_variant_of == null or sd.type_params.len > 0) continue;
                if ((seen.getOrPut(decl) catch @panic("out of memory")).found_existing) continue;
                self.setDeclarationContext(decl);
                const ty = self.resolveName(sd.name);
                if (ty == .unresolved) continue;
                self.admitOpenVariant(&cd.value.data.struct_decl, ty, decl.span);
            },
            // A module reached by NAME is scanned through this same recursion
            // (`scanDecls`), so its members join their sets here too: what a set
            // has as members is what the program declares, not how a consumer
            // spelled the import that reached it.
            .namespace_decl => |ns| if (namespaces.enter(ns.decls)) admitOpenVariantsIn(self, ns.decls, namespaces, seen),
            .scope_decl => |scope| if (namespaces.enter(scope.decls)) admitOpenVariantsIn(self, scope.decls, namespaces, seen),
            else => {},
        }
    }
}

/// Detect whether `Context :: struct {...}` is declared anywhere in the
/// program. Used to gate the implicit `__sx_ctx` param machinery: when
/// `std.sx` is in the dep graph, `Context` is declared and every sx
/// function gets the implicit param. Otherwise the program runs with a
/// bare C ABI (no global Context, no implicit param, no FFI wrappers).
pub fn detectContextDecl(alloc: std.mem.Allocator, decls: []const *const Node) bool {
    var namespaces = ast.DeclLists.init(alloc);
    defer namespaces.deinit();
    return detectContextDeclIn(decls, &namespaces);
}

fn detectContextDeclIn(decls: []const *const Node, namespaces: *ast.DeclLists) bool {
    for (decls) |decl| {
        const found = switch (decl.data) {
            .namespace_decl => |ns| namespaces.enter(ns.decls) and detectContextDeclIn(ns.decls, namespaces),
            .scope_decl => |scope| namespaces.enter(scope.decls) and detectContextDeclIn(scope.decls, namespaces),
            else => isContextDecl(decl),
        };
        if (found) return true;
    }
    return false;
}

pub fn isContextDecl(decl: *const Node) bool {
    return switch (decl.data) {
        .struct_decl => |sd| std.mem.eql(u8, sd.name, "Context"),
        .const_decl => |cd| std.mem.eql(u8, cd.name, "Context") and cd.value.data == .struct_decl,
        else => false,
    };
}

/// Implicit-context mode is on exactly when `decls` declare `Context`.
pub fn adoptContextMode(self: *Lowering, decls: []const *const Node) void {
    self.implicit_ctx_enabled = detectContextDecl(self.alloc, decls);
    self.module.has_implicit_ctx = self.implicit_ctx_enabled;
}

/// Returns true if a sx function declaration should receive the
/// implicit `__sx_ctx` parameter. False for extern-libc bindings,
/// intrinsic / #compiler bodies, and C-conv functions (which keep
/// their literal C ABI). Also false for OS-called entry points
/// (`isExportedEntryName`): main and JNI hooks are invoked by the
/// dyld / JVM with no `__sx_ctx` arg, so the visible signature must
/// not include one. Their bodies are still sx code — they
/// synthesise `&kDefaultContext` at entry and use it as their
/// own `current_ctx_ref`.
pub fn funcWantsImplicitCtx(self: *const Lowering, fd: *const ast.FnDecl) bool {
    if (!self.implicit_ctx_enabled) return false;
    if (fd.abi == .c or fd.abi == .win64) return false;
    // An `@abi(.naked)` function has no frame and no synthetic params — its body
    // is a single asm block reading args from ABI registers. No implicit
    // `__sx_ctx` (it would occupy a register slot the asm doesn't expect).
    // See Function.is_naked.
    if (fd.abi == .naked) return false;
    // An `evaluate` intrinsic is dispatched to a VM handler with exactly the
    // declared args; an implicit `__sx_ctx` prepend would shift every one of them
    // and break the handler's arity check. No sx context, like an extern import.
    // (A build callback is an ordinary sx function the VM runs — it gets the
    // normal implicit-ctx treatment.)
    // `@extern` imports and `@export` defines are external C symbols —
    // C ABI, no sx context.
    if (fd.extern_export != .none) return false;
    return switch (fd.body.data) {
        .intrinsic_expr => false,
        else => !isExportedEntryFunc(self, fd, fd.name),
    };
}

/// Returns true if a fn-pointer of the given type carries an implicit
/// `__sx_ctx` at LLVM slot 0. Default-conv sx fn-pointers do; C-conv
/// (and any non-function type) does not.
pub fn fnPtrTypeWantsCtx(self: *const Lowering, ty: TypeId) bool {
    if (!self.implicit_ctx_enabled) return false;
    if (ty.isBuiltin()) return false;
    const ti = self.module.types.get(ty);
    if (ti != .function) return false;
    return !ti.function.call_conv.isC();
}

pub fn putTypeAlias(self: *Lowering, id: imports.DeclId, name: []const u8, tid: TypeId) void {
    self.program_index.put(.type_alias, id, name, tid);
}
pub fn putModuleConst(self: *Lowering, id: imports.DeclId, name: []const u8, info: program_index_mod.ModuleConstInfo) void {
    self.program_index.put(.module_const, id, name, info);
}
pub fn putGlobal(self: *Lowering, id: imports.DeclId, name: []const u8, info: program_index_mod.GlobalInfo) void {
    self.program_index.put(.global, id, name, info);
}
pub fn dropModuleConst(self: *Lowering, id: imports.DeclId) void {
    self.program_index.dropFact(.module_const, id);
}

/// The identity of the declaration `ref` authors, interning it when the
/// driver's declaration walk never reached it (a comptime- or
/// expansion-registered declaration).
pub fn declId(self: *Lowering, ref: imports.RawDeclRef, source: ?[]const u8) imports.DeclId {
    return self.program_index.internRef(ref, self.environmentForSource(source));
}

/// The identity `ref` already has, without minting one: a read asks this,
/// only a write interns.
pub fn declIdOf(self: *Lowering, ref: imports.RawDeclRef) ?imports.DeclId {
    return self.program_index.idForRef(ref);
}

/// The IR function `fd` owns, or null before it is declared.
pub fn declFuncId(self: *Lowering, fd: *const ast.FnDecl) ?FuncId {
    return self.fn_decl_fids.get(self.declIdOf(.{ .fn_decl = fd }) orelse return null);
}

/// The IR function of `fd`, an `@extern` or intrinsic declaration, declared in
/// its own context on first use.
pub fn stubFuncId(self: *Lowering, fd: *const ast.FnDecl) ?FuncId {
    if (self.declFuncId(fd)) |fid| return fid;
    const saved_source = self.lexicalContext();
    self.setFunctionContext(fd);
    self.declareFunction(fd, fd.name);
    self.restoreLexicalContext(saved_source);
    return self.declFuncId(fd);
}

/// Give `fd` its IR function.
pub fn bindDeclFuncId(self: *Lowering, fd: *const ast.FnDecl, fid: FuncId) void {
    self.fn_decl_fids.put(self.declId(.{ .fn_decl = fd }, fd.body.source_file), fid) catch {};
}

/// Scan pass 0, also run by the module-scope expansion before it folds a
/// driver: a condition may name a module constant, and a constant is a fact
/// the expansion must already have.
pub fn registerLiteralModuleConsts(self: *Lowering, decls: []const *const Node) void {
    // Eager array dimensions need numeric constants before type aliases resolve.
    for (decls) |decl| {
        if (decl.data != .const_decl) continue;
        self.setDeclarationContext(decl);
        const cd = decl.data.const_decl;
        const numeric_annotation: ?TypeId = if (cd.type_annotation) |ta| blk: {
            const name = switch (ta.data) {
                .type_expr => |te| if (te.is_raw) break :blk null else te.name,
                .identifier => |id| if (id.is_raw) break :blk null else id.name,
                else => break :blk null,
            };
            const ty = TypeResolver.resolvePrimitive(name) orelse break :blk null;
            break :blk if (isFloat(ty) or self.isIntEx(ty)) ty else null;
        } else null;
        switch (cd.value.data) {
            .int_literal => {
                const info = program_index_mod.ModuleConstInfo{ .value = cd.value, .ty = numeric_annotation orelse .i64, .declared_type = numeric_annotation };
                self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, info);
            },
            .char_literal => {
                const info = program_index_mod.ModuleConstInfo{ .value = cd.value, .ty = numeric_annotation orelse .i64, .declared_type = numeric_annotation };
                self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, info);
            },
            .float_literal => {
                const info = program_index_mod.ModuleConstInfo{ .value = cd.value, .ty = numeric_annotation orelse .f64, .declared_type = numeric_annotation };
                self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, info);
            },
            .binary_op, .unary_op => {
                const info = program_index_mod.ModuleConstInfo{ .value = cd.value, .ty = numeric_annotation orelse .i64, .declared_type = numeric_annotation };
                self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, info);
            },
            .call => if (Lowering.layoutQuery(cd.value) != null) {
                const info = program_index_mod.ModuleConstInfo{ .value = cd.value, .ty = numeric_annotation orelse .i64, .declared_type = numeric_annotation };
                self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, info);
            },
            .field_access => if (type_bridge.typeInfoIntProjection(cd.value)) {
                const info = program_index_mod.ModuleConstInfo{ .value = cd.value, .ty = numeric_annotation orelse .i64, .declared_type = numeric_annotation };
                self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, info);
            } else if (cd.type_annotation == null) {
                if (comptimeScalarType(self, cd.value)) |ty|
                    self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, .{ .value = cd.value, .ty = ty });
            },
            // Bool/string literal consts carry their real type — registering
            // them here (not just in declaration-ordered pass 1) lets a
            // const ALIAS chain below resolve through them regardless of
            // declaration order. An ANNOTATED one waits for pass 2: only the
            // resolved annotation says what it is, and an alias that copied
            // the literal's own type here would keep it.
            .bool_literal => if (cd.type_annotation == null) {
                const info = program_index_mod.ModuleConstInfo{ .value = cd.value, .ty = .bool };
                self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, info);
            },
            .string_literal => if (cd.type_annotation == null) {
                const info = program_index_mod.ModuleConstInfo{ .value = cd.value, .ty = .string };
                self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, info);
            },
            else => {},
        }
    }
}

/// The exact type of a scalar comptime constant that `node` reads
/// (`@host.safety`, `@host.cpu.x86.pclmul`), or null when `node` reads none.
fn comptimeScalarType(self: *Lowering, node: *const Node) ?TypeId {
    return switch (self.evalComptimeValue(node).get() orelse return null) {
        .bool_val => .bool,
        .int_val => .i64,
        .enum_tag => |et| et.ty,
        .target_variant, .struct_val => null,
    };
}

/// Return declarations not yet claimed by any scan; namespace nodes stay in
/// the list so recursive scans still enter their target declarations.
fn freshDecls(self: *Lowering, decls: []const *const Node) []const *const Node {
    var out = std.ArrayList(*const Node).empty;
    // A declaration can be listed more than once. The scan claims it at its
    // first entry and skips the others, and its namespace steps walk every
    // entry after each namespace: only the first entry is kept.
    var listed = std.AutoHashMap(*const Node, void).init(self.alloc);
    defer listed.deinit();
    for (decls) |decl| {
        if (decl.data == .namespace_decl) {
            out.append(self.alloc, decl) catch @panic("out of memory");
            continue;
        }
        if (self.scanned_decls.contains(decl)) continue;
        if ((listed.getOrPut(decl) catch @panic("out of memory")).found_existing) continue;
        out.append(self.alloc, decl) catch @panic("out of memory");
    }
    const fresh = out.toOwnedSlice(self.alloc) catch @panic("out of memory");
    if (fresh.len == 0 or !self.expansion.scheduled()) return fresh;
    const filtered = withoutPendingReads(self, fresh);
    if (filtered.ptr != fresh.ptr) self.alloc.free(fresh);
    return filtered;
}

/// While a driver decides, a declaration that reads a name an undecided group
/// can still declare is left to a later scan, with every declaration that reads
/// its name: registered now, it would bind that name's absence. Each one left is
/// held under the name it waits on, so a read of it waits too.
fn withoutPendingReads(self: *Lowering, decls: []const *const Node) []const *const Node {
    var arena = std.heap.ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    for (decls) |decl| if (nodeDeclId(self, decl)) |id| {
        _ = self.held_decls.remove(id);
    };
    const contributions = self.expansion.contributions(self.program_index.declarations());
    defer self.alloc.free(contributions.declarations);
    defer self.alloc.free(contributions.spreads);
    defer self.alloc.free(contributions.imports);
    // A pending spread or import can contribute any name.
    const bounded = contributions.spreads.len == 0 and contributions.imports.len == 0;
    if (bounded and contributions.declarations.len == 0) return decls;
    var contributed = std.StringHashMap(void).init(arena.allocator());
    for (contributions.declarations) |d| contributed.put(d.info().name, {}) catch @panic("out of memory");
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    const reads = arena.allocator().alloc([]const []const u8, decls.len) catch @panic("out of memory");
    const awaits = arena.allocator().alloc(?[]const u8, decls.len) catch @panic("out of memory");
    var left_names = std.StringHashMap([]const u8).init(arena.allocator());
    for (decls, reads, awaits) |decl, *read, *awaited| {
        var collector = ReadCollector{ .alloc = arena.allocator() };
        collector.node(decl);
        read.* = collector.reads.items;
        self.setDeclarationContext(decl);
        awaited.* = for (read.*) |name| {
            if (bounded and readOf(void, &.{name}, &contributed) == null) continue;
            if (readPending(self, name, decl.source_file orelse self.main_file)) |pending| break pending;
        } else null;
        if (awaited.*) |pending| if (decl.data.declName()) |name| left_names.put(name, pending) catch @panic("out of memory");
    }
    var grew = left_names.count() > 0;
    while (grew) {
        grew = false;
        for (decls, reads, awaits) |decl, read, *awaited| {
            if (awaited.* != null) continue;
            awaited.* = readOf([]const u8, read, &left_names) orelse continue;
            if (decl.data.declName()) |name| {
                left_names.put(name, awaited.*.?) catch @panic("out of memory");
                grew = true;
            }
        }
    }
    var out = std.ArrayList(*const Node).empty;
    for (decls, awaits) |decl, awaited| {
        const pending = awaited orelse {
            out.append(self.alloc, decl) catch @panic("out of memory");
            continue;
        };
        if (nodeDeclId(self, decl)) |id| self.held_decls.put(id, self.alloc.dupe(u8, pending) catch @panic("out of memory")) catch @panic("out of memory");
    }
    return out.toOwnedSlice(self.alloc) catch @panic("out of memory");
}

fn nodeDeclId(self: *Lowering, decl: *const Node) ?imports.DeclId {
    return declIdOf(self, imports.rawDeclRefOf(decl) orelse return null);
}

/// The name a read waits on, where an undecided group can still declare it.
fn readPending(self: *Lowering, name: []const u8, from: ?[]const u8) ?[]const u8 {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return self.pendingLookup(null, name);
    const pending = switch (self.qualifiedMemberVerdictFrom(name, from orelse return null)) {
        .missing => |m| self.namespaceMissPending(m),
        .not_qualified => self.bareNamePending(name[0..dot]),
        .selected, .ambiguous => false,
    };
    return if (pending) name else null;
}

/// Parks the fold on the first name `node` reads that an undecided group can
/// still declare.
pub fn pendingReadWaits(self: *Lowering, node: *const Node) bool {
    if (!self.expansion.scheduled()) return false;
    var arena = std.heap.ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    var collector = ReadCollector{ .alloc = arena.allocator() };
    collector.node(node);
    for (collector.reads.items) |name| if (readPending(self, name, self.current_source_file orelse self.main_file)) |pending| {
        self.awaitFact(std.fmt.allocPrint(self.alloc, "'{s}' to be declared", .{pending}) catch @panic("out of memory"));
        return true;
    };
    return false;
}

/// The entry of `names` under the first segment of `reads` it holds.
fn readOf(comptime V: type, reads: []const []const u8, names: *const std.StringHashMap(V)) ?V {
    for (reads) |read| {
        var segments = std.mem.splitScalar(u8, read, '.');
        while (segments.next()) |segment| if (names.get(segment)) |entry| return entry;
    }
    return null;
}

/// The names a declaration reads outside its function bodies, which lower
/// against the program as it stands when they are reached.
const ReadCollector = struct {
    alloc: Allocator,
    reads: std.ArrayList([]const u8) = .empty,

    fn add(c: *ReadCollector, name: []const u8) void {
        if (name.len > 0) c.reads.append(c.alloc, name) catch @panic("out of memory");
    }

    fn node(c: *ReadCollector, n: *const Node) void {
        switch (n.data) {
            .identifier => |id| c.add(id.name),
            .type_expr => |te| {
                if (!te.is_generic) c.add(te.name);
                c.value([]const *Node, te.protocol_constraints);
            },
            .field_access => |fa| if (c.path(n)) |dotted| c.add(dotted) else c.node(fa.object),
            .parameterized_type_expr => |pt| {
                c.add(pt.name);
                c.value([]const *Node, pt.args);
            },
            .struct_literal => |sl| {
                if (sl.struct_name) |name| c.add(name);
                c.value(ast.StructLiteral, sl);
            },
            .impl_block => |ib| {
                c.add(ib.protocol_name);
                c.add(ib.target_type);
                c.value(ast.ImplBlock, ib);
            },
            .fn_decl => |fd| {
                c.value([]const ast.Param, fd.params);
                c.value(?*Node, fd.return_type);
                c.value([]const ast.StructTypeParam, fd.type_params);
                // A type function's body is what a type position that calls it reads.
                if (fnReturnsTypeValue(&fd)) c.node(fd.body);
            },
            .lambda => |l| {
                c.value([]const ast.Param, l.params);
                c.value(?*Node, l.return_type);
                c.value([]const ast.StructTypeParam, l.type_params);
            },
            .namespace_decl => {},
            inline else => |payload| c.value(@TypeOf(payload), payload),
        }
    }

    fn path(c: *ReadCollector, n: *const Node) ?[]const u8 {
        return switch (n.data) {
            .identifier => |id| id.name,
            .field_access => |fa| std.fmt.allocPrint(c.alloc, "{s}.{s}", .{ c.path(fa.object) orelse return null, fa.field }) catch @panic("out of memory"),
            else => null,
        };
    }

    fn value(c: *ReadCollector, comptime T: type, v: T) void {
        if (comptime !ast.holdsNode(T)) return;
        switch (@typeInfo(T)) {
            .pointer => |p| switch (p.size) {
                .one => c.node(v),
                .slice => for (v) |elem| c.value(p.child, elem),
                else => {},
            },
            .optional => |o| if (v) |inner| c.value(o.child, inner),
            .@"struct" => |s| inline for (s.fields) |f| c.value(f.type, @field(v, f.name)),
            .@"union" => switch (v) {
                inline else => |payload| c.value(@TypeOf(payload), payload),
            },
            else => {},
        }
    }
};

/// Claim `decl` for the registration loop; false once any scan has registered
/// it. The claim is taken where the loop REACHES a declaration, not where the
/// list is filtered: the loop recurses into a namespaced module holding the
/// same declarations, so a claim taken up front hides the ones the loop has
/// not reached yet and the recursion registers a struct ahead of the generic
/// template its field head names.
fn claimDecl(self: *Lowering, decl: *const Node) bool {
    if (decl.data == .namespace_decl) return true;
    const gop = self.scanned_decls.getOrPut(decl) catch return true;
    return !gop.found_existing;
}

/// Pass 1: Scan declarations — register ASTs and extern stubs, but don't lower bodies.
pub fn scanDecls(self: *Lowering, all_decls: []const *const Node) void {
    scanDeclsIn(self, all_decls, &.{});
}

fn scanDeclsIn(self: *Lowering, all_decls: []const *const Node, outer_unclaimed: []const *const Node) void {
    const scoped = ast.scopeDeclarations(self.alloc, all_decls) catch @panic("out of memory");
    defer self.alloc.free(scoped);
    const decls = freshDecls(self, scoped);
    defer self.alloc.free(decls);
    if (decls.len == 0) return;
    registerLiteralModuleConsts(self, decls);
    for (decls) |decl| {
        if (decl.data == .const_decl and decl.data.const_decl.value.data == .comptime_expr)
            self.comptime_global_names.put(decl.data.const_decl.name, {}) catch @panic("out of memory");
    }
    // Pass 0a': const ALIASES of consts (`B :: A`, chains of any depth /
    // declaration order). A bare-identifier RHS registers here, exactly as
    // the expression spelling `B :: A + 0` does. Register it with its
    // TARGET's type (the typer reads `ty`, so a placeholder would break
    // `if B` on a bool chain); the value node stays the identifier —
    // `emitModuleConst`'s expression arm lowers it through the target.
    // Only a target that IS a registered module const qualifies; an
    // identifier naming a type / function / global keeps its existing
    // behavior. Fixpoint over the decl list so chain order doesn't matter;
    // each productive round registers at least one new name, so the loop is
    // bounded by the decl count (no arbitrary round cap). An
    // unresolvable or cyclic alias simply never registers; a cycle is
    // diagnosed by `followAliasChain` during fn-alias registration and the
    // use site still reports the unresolved name.
    registerConstAliases(self, decls);
    // Pass 0b: reserve every GENUINE same-name NAMED-TYPE shadow's DISTINCT
    // nominal slot BEFORE the registration loop resolves any fields (struct,
    // enum and union alike). A field / variant type referencing a shadow name —
    // self (`next: *Box`), or a forward / mutual ref to a shadow declared LATER
    // in the same module (`peer: *Node`) — then binds to its OWN nominal TypeId
    // via `type_decl_tids`, never the global findByName first-author fallback

    //
    // "Genuine" = ≥2 DISTINCT decls in THIS scan author the name (so it needs
    // ≥2 distinct nominal TypeIds). Grouping is by NAME ONLY: same-KIND authors
    // (two `struct Foo`s) and CROSS-KIND authors (an imported `E :: struct {}`
    // plus a local `E :: error { ... }`) form one shadow group alike — a
    // forward reference from a fn signature must bind its OWN file's author
    // whatever its kind, and without the up-front reservation the signature's
    // `findByName` fallback binds whichever author interned first (the
    // imported struct wins, so the signature and the body — resolved
    // source-aware AFTER registration — disagree about the same param). Each
    // decl still reserves through its own kind's reserver, so the reserved
    // slot's kind always matches its later registration (the
    // `updatePreservingKey` key-stability requirement). Gating on the scanned
    // decls — NOT `nameHasMultipleTypeAuthors` (the raw import facts, which
    // over-count one file reached via two un-normalized import spellings, e.g.
    // `math/matrix44` pulled in twice) — keeps a single-real-decl name on the
    // id-0 path. ALL authors of a genuine shadow
    // reserve, in declaration order: the FIRST at id 0, the rest at fresh
    // nonzero ids, matching the per-decl registration order so the
    // first-author-keeps-0 assignment holds.
    var fresh_type_names = std.StringHashMap(*const anyopaque).init(self.alloc);
    defer fresh_type_names.deinit();
    var genuine_shadows = std.StringHashMap(void).init(self.alloc);
    defer genuine_shadows.deinit();
    for (decls) |decl| {
        const td = topLevelTypeDecl(decl) orelse continue;
        if (td.isGeneric()) continue;
        const gop = fresh_type_names.getOrPut(td.name()) catch continue;
        if (gop.found_existing) {
            if (gop.value_ptr.* != td.key()) genuine_shadows.put(td.name(), {}) catch {};
        } else gop.value_ptr.* = td.key();
    }
    if (fresh_type_names.count() > 0 and decls.len < scoped.len) {
        for (scoped) |decl| {
            const td = topLevelTypeDecl(decl) orelse continue;
            if (td.isGeneric()) continue;
            if (fresh_type_names.get(td.name())) |first_key| {
                if (first_key != td.key() and self.scanned_decls.contains(decl))
                    genuine_shadows.put(td.name(), {}) catch {};
            }
        }
    }
    if (genuine_shadows.count() > 0) {
        for (decls) |decl| {
            const td = topLevelTypeDecl(decl) orelse continue;
            if (td.isGeneric()) continue;
            if (!genuine_shadows.contains(td.name())) continue;
            self.setDeclarationContext(decl);
            self.reserveShadowSlot(td);
        }
    }
    reserveStructLayouts(self, decls);
    // The signatures below resolve their `!` channels against these bindings; a
    // channel resolved before its operands bind keeps a member-less placeholder.
    reserveErrorSetSlots(self, decls);
    self.resolveForwardIdentifierAliases(decls);
    resolveErrorCompositionAliases(self, decls);
    const main_src = if (self.namespace_scan_depth == 0) canonicalScanSource(self, self.main_file) else null;
    if (main_src) |src| enterActiveScanSource(self, src);
    defer if (main_src) |src| leaveActiveScanSource(self, src);
    const deferred_base = self.deferred_namespace_decls.items.len;
    var local_decls: std.ArrayListUnmanaged(*const Node) = .empty;
    defer local_decls.deinit(self.alloc);
    var local_vars: std.ArrayListUnmanaged(*const Node) = .empty;
    defer local_vars.deinit(self.alloc);
    for (decls, 0..) |decl, idx| {
        if (!claimDecl(self, decl)) continue;
        if (decl.data == .namespace_decl) {
            self.setDeclarationContext(decl);
            const ns = &decl.data.namespace_decl;
            self.registerNamespacedRuntimeClasses(ns);
            if (self.main_file != null and self.scanned_namespaces.enter(ns.decls)) {
                const owner_src = canonicalScanSource(self, decl.source_file);
                if (owner_src) |src| enterActiveScanSource(self, src);
                defer if (owner_src) |src| leaveActiveScanSource(self, src);

                var reachable = std.StringHashMap(void).init(self.alloc);
                defer reachable.deinit();
                const is_cyclic = inspectNamespaceReachability(self, ns.target_module_path, owner_src, &reachable);
                const remaining = decls[idx + 1 ..];
                const waits_on_remaining = namespaceWaitsOnRemaining(
                    self,
                    ns.decls,
                    local_decls.items,
                    remaining,
                    outer_unclaimed,
                    &reachable,
                );
                if (!waits_on_remaining) {
                    flushReadyDependencies(self, &local_decls, remaining, outer_unclaimed, &reachable);
                }

                // Sources with unfinished declarations in this frame stay active
                // across the recursive scan so nested namespaces cannot finish first.
                var held_sources: std.ArrayListUnmanaged([]const u8) = .empty;
                defer {
                    for (held_sources.items) |src| leaveActiveScanSource(self, src);
                    held_sources.deinit(self.alloc);
                }
                if (local_decls.items.len > 0) {
                    var seen_held = std.StringHashMap(void).init(self.alloc);
                    defer seen_held.deinit();
                    for (local_decls.items) |local_decl| {
                        const src = canonicalScanSource(self, local_decl.source_file) orelse continue;
                        if (self.active_scan_sources.contains(src)) continue;
                        const gop = seen_held.getOrPut(src) catch @panic("out of memory");
                        if (!gop.found_existing) {
                            enterActiveScanSource(self, src);
                            held_sources.append(self.alloc, src) catch @panic("out of memory");
                        }
                    }
                }

                var next_unclaimed: std.ArrayListUnmanaged(*const Node) = .empty;
                defer next_unclaimed.deinit(self.alloc);
                appendUnclaimedNodes(self, &next_unclaimed, outer_unclaimed);
                appendUnclaimedNodes(self, &next_unclaimed, remaining);

                const prev_cyclic = self.in_cyclic_namespace;
                self.in_cyclic_namespace = is_cyclic or waits_on_remaining;
                defer self.in_cyclic_namespace = prev_cyclic;
                self.namespace_scan_depth += 1;
                defer self.namespace_scan_depth -= 1;
                scanDeclsIn(self, ns.decls, next_unclaimed.items);
            }
            continue;
        }
        local_decls.append(self.alloc, decl) catch @panic("out of memory");
        if (decl.data == .var_decl) local_vars.append(self.alloc, decl) catch @panic("out of memory");
        self.setDeclarationContext(decl);
        switch (decl.data) {
            .fn_decl => |fd| {
                // First-wins on a bare-name collision, matching `mergeFlat`:
                // a later namespace recursion that re-introduces a same-named
                // function (e.g. a second module also exporting `parse`) must
                // not take the name from the author already behind it. The
                // shadowed author stays reachable through its qualified name
                // and through its own identity.
                const name = self.atScopedName(&decl.data.fn_decl) orelse fd.name;
                if (!self.program_index.contains(.function, name))
                    self.program_index.registerFunction(name, &decl.data.fn_decl, self.functionEnvironment(&decl.data.fn_decl));
                self.declareFunction(&decl.data.fn_decl, name);
            },
            .const_decl => |cd| {
                if (cd.value.data == .fn_decl) {
                    if (!self.program_index.contains(.function, cd.name))
                        self.program_index.registerFunction(cd.name, &cd.value.data.fn_decl, self.functionEnvironment(&cd.value.data.fn_decl));
                    self.declareFunction(&cd.value.data.fn_decl, cd.name);
                } else if (cd.value.data == .struct_decl) {
                    self.registerStructDecl(&cd.value.data.struct_decl, decl.source_file);
                } else if (cd.value.data == .enum_decl) {
                    // Per-decl nominal identity for enum/payload enum types
                    self.registerEnumDecl(&cd.value.data.enum_decl);
                } else if (cd.value.data == .union_decl) {
                    // Per-decl nominal identity for plain union types
                    self.registerUnionDecl(&cd.value.data.union_decl);
                } else if (isCompositeAliasRhs(cd.value.data)) {
                    // COMPOSITE type alias — tuple / array / slice / optional /
                    // pointer / many-pointer / function / closure RHS
                    // (`NT :: Tuple(a: i64, b: bool)`, `Bad :: [3]T`,
                    // `S :: []T`, `O :: ?T`, `P :: *T`, `F :: (T) -> U`,
                    // `CB :: Closure(T) -> U`). Register EAGERLY only when every
                    // element/pointee/param/return leaf ALREADY resolves (normal
                    // declaration order) so later-in-file fn signatures see the
                    // alias. Resolving an element that references a LATER decl
                    // would mint a permanent empty-struct stub under the
                    // element's name — never adopted for aliases, a silently
                    // size-0 wrong layout forever, for every composite kind
                    // — so those DEFER to the
                    // `resolveCompositeAliases` fixpoint after the forward-alias
                    // fixpoint below, where the element is ADOPTED once its
                    // decl has been seen (`A :: [2]B; B :: i64`).
                    if (typeNodeLeavesReady(self, cd.value, decl.source_file)) {
                        registerCompositeAlias(self, &decl.data.const_decl, decl.source_file);
                    }
                } else if (cd.value.data == .type_expr) {
                    // Bare-name type alias: MyFloat :: f64;  A :: B.
                    // A `.type_expr` RHS is a single name leaf — resolved
                    // statelessly here, then re-tried by the source-aware
                    // `resolveForwardIdentifierAliases` fixpoint if it names a
                    // forward decl. (Composite RHS shapes take the deferred,
                    // stub-hardened branch above.)
                    const target_ty = type_bridge.resolveAstType(cd.value, &self.module.types, &self.program_index);
                    self.putTypeAlias(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, target_ty);
                } else if (cd.value.data == .identifier or cd.value.data == .field_access) {
                    // FN alias: `print2 :: print;` /
                    // `my_print :: s.print;`. When the alias chain terminates
                    // at a fn decl, the ALIAS name selects the target's decl
                    // in the function index — every dispatch path (early
                    // pack/comptime/generic, plain lazy-lower, plan-side
                    // return typing) reads it, so the alias dispatches exactly
                    // like the target. Absent-only: a real same-name fn keeps
                    // its slot (same-name re-exports are a no-op — the target
                    // already owns the name).
                    if (self.current_source_file orelse self.main_file) |from| {
                        if (self.aliasedFnDecl(&decl.data.const_decl, from)) |target_fd| {
                            if (!self.program_index.contains(.function, cd.name))
                                self.program_index.registerFunction(cd.name, target_fd, self.functionEnvironment(target_fd));
                        }
                    }
                    if (cd.value.data == .identifier) {
                        const rhs = cd.value.data.identifier;
                        if (self.current_source_file orelse self.main_file) |from| {
                            switch (self.selectNominalLeaf(rhs.name, self.environmentForSource(from).?, rhs.is_raw)) {
                                .resolved => |tid| self.putTypeAlias(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, tid),
                                // `.ambiguous` (same-name RHS authored by ≥2 flat
                                // imports) leaves A unwritten like `.not_visible`;
                                // the loud diagnostic fires where A is USED.
                                .pending, .forward, .undeclared, .not_visible, .private_elsewhere, .not_a_type, .ambiguous => {},
                            }
                        }
                    } else if (cd.value.data == .field_access) {
                        // Qualified type alias: `Alias :: foreign.P`, including
                        // a nested namespace prefix. Resolve every edge from the
                        // alias AUTHOR's source and retain the exact terminal
                        // target. A forward target remains unwritten and is
                        // retried by the post-scan fixpoint.
                        if (self.current_source_file orelse self.main_file) |from| {
                            const path = self.qualifiedTypeName(cd.value) orelse continue;
                            defer self.alloc.free(path);
                            switch (self.qualifiedMemberVerdictFrom(path, from)) {
                                .selected => |sel| {
                                    // A field-access RHS can alias a VALUE const
                                    // just as readily as a nominal type
                                    // (`N :: facade.engine.COUNT`). Register the
                                    // exact selected source's const before trying
                                    // the type domain; otherwise the type probe
                                    // correctly says `.undeclared` and the alias
                                    // is silently lost at runtime. The stored RHS
                                    // remains the qualified node, so emission and
                                    // nested const folding re-prove the same path.
                                    if (self.program_index.get(.module_const, sel.author.id)) |target| {
                                        self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, .{ .value = cd.value, .ty = target.ty, .poisoned = target.poisoned });
                                    } else switch (self.selectNominalLeaf(sel.member, self.program_index.declaration(sel.author.id).environment.?, cd.value.data.field_access.field_is_raw)) {
                                        .resolved => |tid| self.putTypeAlias(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, tid),
                                        .pending, .forward, .undeclared, .not_visible, .private_elsewhere, .not_a_type, .ambiguous => {},
                                    }
                                },
                                .missing => |m| if (!self.namespaceMissWaits(m)) {
                                    if (self.diagnostics) |d|
                                        d.addFmt(.err, cd.value.span, "namespace '{s}' has no member '{s}'", .{ m.namespace, m.member });
                                },
                                .ambiguous => |alias| if (self.diagnostics) |d|
                                    alias.diagnose(d, cd.value.span),
                                .not_qualified => {},
                            }
                        }
                    }
                }
                if (self.program_index.forRef(.type_alias, .{ .const_decl = &decl.data.const_decl }) == null and
                    (!self.in_cyclic_namespace or callOrParamTypeAliasReady(self, decl)))
                {
                    registerCallOrParamTypeAlias(self, decl);
                }
                // comptime_expr handled in Pass 2

                // Typed value constants (`AF_INET :i32: 2`) are registered in
                // pass 2 below — after the forward-alias fixpoint — so a
                // forward identifier alias in the annotation resolves to its
                // target instead of a fabricated stub. Untyped
                // literal constants carry no annotation to resolve, so they
                // stay here (their type comes from the literal).
                if (cd.type_annotation == null) {
                    // Untyped literal constants (e.g. UI_VERT_SRC :: @string GLSL...GLSL;).
                    // An aggregate-valued one registers in pass 1c' instead —
                    // its value node is final only once the brace front runs.
                    const lit_ty: ?TypeId = switch (cd.value.data) {
                        .string_literal => .string,
                        .int_literal => .i64,
                        .float_literal => .f64,
                        .bool_literal => .bool,
                        .char_literal => .i64,
                        else => null,
                    };
                    if (lit_ty) |ty| {
                        const info = program_index_mod.ModuleConstInfo{ .value = cd.value, .ty = ty };
                        self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, info);
                    }
                }
            },
            .struct_decl => {
                self.registerStructDecl(&decl.data.struct_decl, decl.source_file);
            },
            .enum_decl => {
                // Per-decl nominal identity for enum/payload enum types
                self.registerEnumDecl(&decl.data.enum_decl);
            },
            .union_decl => {
                // Per-decl nominal identity for plain union types
                self.registerUnionDecl(&decl.data.union_decl);
            },
            .error_set_decl => {
                self.registerErrorSetDecl(decl);
            },
            .protocol_decl => {
                self.registerProtocolDecl(&decl.data.protocol_decl);
            },
            .open_set_decl => {
                self.registerOpenSetDecl(&decl.data.open_set_decl, decl);
            },
            .impl_block => {
                self.protocolResolver().registerImplBlock(&decl.data.impl_block, decl);
            },
            .spread_decl => {
                var resolver = self.resolver();
                const target = resolver.spreadTarget(self.lookupContext(self.current_environment.?), decl);
                if (target.diagnostic()) |text| if (self.diagnostics) |d| d.add(.err, text, decl.span);
            },
            .runtime_class_decl => {
                self.registerRuntimeClassDecl(&decl.data.runtime_class_decl);
            },
            .namespace_decl => unreachable,
            .ufcs_alias => |ua| {
                if (decl.visibility == .private) {
                    // A private alias dispatches only in its declaring file
                    // and must not claim the program-wide slot away from a
                    // public same-name alias. (Same-name aliases across
                    // modules already share one last-wins slot; a private
                    // one only occupies it while no public author exists.)
                    if (!self.program_index.contains(.ufcs_alias, ua.name)) {
                        const authority = decl.source_file orelse self.current_source_file orelse self.main_file;
                        self.program_index.put(.ufcs_alias, self.program_index.internDecl(decl, self.environmentForSource(decl.source_file)), ua.name, .{ .target = ua.target, .private_source = authority });
                    }
                } else {
                    self.program_index.put(.ufcs_alias, self.program_index.internDecl(decl, self.environmentForSource(decl.source_file)), ua.name, .{ .target = ua.target });
                }
            },
            // Top-level globals are registered in a second pass (below),
            // after the forward-alias fixpoint, so a forward identifier
            // alias used as a global's type annotation resolves.
            .var_decl => {},
            else => {},
        }
    }
    if (self.namespace_scan_depth > 0 and self.in_cyclic_namespace) {
        self.deferred_namespace_decls.appendSlice(self.alloc, local_decls.items) catch @panic("out of memory");
        self.namespace_globals.appendSlice(self.alloc, local_vars.items) catch @panic("out of memory");
        return;
    }
    if (self.deferred_namespace_decls.items.len > deferred_base) {
        const deferred = self.alloc.dupe(*const Node, self.deferred_namespace_decls.items[deferred_base..]) catch @panic("out of memory");
        defer self.alloc.free(deferred);
        self.deferred_namespace_decls.items.len = deferred_base;
        for (deferred) |decl| {
            if (decl.data == .const_decl and
                self.program_index.forRef(.type_alias, .{ .const_decl = &decl.data.const_decl }) != null)
                continue;
            self.setDeclarationContext(decl);
            registerCallOrParamTypeAlias(self, decl);
        }
        const combined = self.alloc.alloc(*const Node, local_decls.items.len + deferred.len) catch @panic("out of memory");
        defer self.alloc.free(combined);
        @memcpy(combined[0..local_decls.items.len], local_decls.items);
        @memcpy(combined[local_decls.items.len..], deferred);
        finishScannedDecls(self, combined);
    } else {
        finishScannedDecls(self, local_decls.items);
    }
    if (self.namespace_scan_depth > 0) {
        self.namespace_globals.appendSlice(self.alloc, local_vars.items) catch @panic("out of memory");
        return;
    }
    // Every mutable-global symbol exists, so relocatable initializers can
    // refer forward as well as backward (`p : *T = @later`).
    if (self.namespace_globals.items.len > 0) {
        const globals = self.namespace_globals.toOwnedSlice(self.alloc) catch @panic("out of memory");
        defer self.alloc.free(globals);
        initializeTopLevelGlobals(self, globals);
    }
    initializeTopLevelGlobals(self, local_vars.items);
}

fn canonicalScanSource(self: *Lowering, path: ?[]const u8) ?[]const u8 {
    const raw = path orelse return null;
    const table = self.program_index.declarations();
    const env = table.fileEnvironment(raw) orelse
        (table.internEnvironment(raw, &.{}) catch @panic("out of memory"));
    return table.environment(env).source;
}

fn enterActiveScanSource(self: *Lowering, src: []const u8) void {
    const gop = self.active_scan_sources.getOrPut(src) catch @panic("out of memory");
    if (gop.found_existing) {
        gop.value_ptr.* += 1;
    } else {
        gop.value_ptr.* = 1;
    }
}

fn leaveActiveScanSource(self: *Lowering, src: []const u8) void {
    if (self.active_scan_sources.getPtr(src)) |count| {
        if (count.* <= 1) {
            _ = self.active_scan_sources.remove(src);
        } else {
            count.* -= 1;
        }
    }
}

/// Populate `reachable` with canonical module paths reachable from `start`
/// through `import_graph` and `flat_import_graph` without expanding past
/// active scan sources. True when an edge reaches an active source.
fn collectReachableModules(
    self: *Lowering,
    start: []const u8,
    owner_src: ?[]const u8,
    reachable: *std.StringHashMap(void),
) bool {
    const import_graph = self.program_index.import_graph;
    const flat_graph = self.program_index.flat_import_graph;
    if (owner_src == null or !std.mem.eql(u8, start, owner_src.?)) {
        if (self.active_scan_sources.contains(start)) return true;
    }
    reachable.put(start, {}) catch @panic("out of memory");
    if (import_graph == null and flat_graph == null) return false;
    var is_cyclic = false;
    var queue: std.ArrayListUnmanaged([]const u8) = .empty;
    defer queue.deinit(self.alloc);
    queue.append(self.alloc, start) catch @panic("out of memory");
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const cur = queue.items[head];
        const graphs = [_]?*std.StringHashMap(std.StringHashMap(void)){ import_graph, flat_graph };
        for (graphs) |maybe_graph| {
            const graph = maybe_graph orelse continue;
            const edges = graph.getPtr(cur) orelse continue;
            var it = edges.keyIterator();
            while (it.next()) |edge_ptr| {
                const next = canonicalScanSource(self, edge_ptr.*) orelse continue;
                if (self.active_scan_sources.contains(next)) {
                    is_cyclic = true;
                    continue;
                }
                const gop = reachable.getOrPut(next) catch @panic("out of memory");
                if (!gop.found_existing) queue.append(self.alloc, next) catch @panic("out of memory");
            }
        }
    }
    return is_cyclic;
}

/// True when `target_module_path` reaches an active enclosing scan source
/// through `import_graph` or `flat_import_graph`. Populates `reachable` with
/// every non-active canonical module path reachable from `target_module_path`.
fn inspectNamespaceReachability(
    self: *Lowering,
    target_module_path: []const u8,
    owner_src: ?[]const u8,
    reachable: *std.StringHashMap(void),
) bool {
    const start = canonicalScanSource(self, target_module_path) orelse return false;
    return collectReachableModules(self, start, owner_src, reachable);
}

fn appendUnclaimedNodes(
    self: *Lowering,
    out: *std.ArrayListUnmanaged(*const Node),
    nodes: []const *const Node,
) void {
    for (nodes) |decl| {
        if (decl.data != .namespace_decl and self.scanned_decls.contains(decl)) continue;
        out.append(self.alloc, decl) catch @panic("out of memory");
    }
}

fn collectUnclaimedSources(
    self: *Lowering,
    remaining: []const *const Node,
    outer_unclaimed: []const *const Node,
) std.StringHashMap(void) {
    var sources = std.StringHashMap(void).init(self.alloc);
    for ([_][]const *const Node{ outer_unclaimed, remaining }) |list| {
        for (list) |decl| {
            if (decl.data != .namespace_decl and self.scanned_decls.contains(decl)) continue;
            const src = canonicalScanSource(self, decl.source_file orelse self.main_file) orelse continue;
            sources.put(src, {}) catch @panic("out of memory");
        }
    }
    return sources;
}

fn collectDeferredSources(self: *Lowering) std.StringHashMap(void) {
    var sources = std.StringHashMap(void).init(self.alloc);
    for (self.deferred_namespace_decls.items) |decl| {
        const src = canonicalScanSource(self, decl.source_file orelse self.main_file) orelse continue;
        sources.put(src, {}) catch @panic("out of memory");
    }
    return sources;
}

fn collectNamespaceDeclNodes(
    alloc: Allocator,
    decls: []const *Node,
    nodes: *std.AutoHashMap(*const Node, void),
    visited: *ast.DeclLists,
) void {
    if (!visited.enter(decls)) return;
    const scoped = ast.scopeDeclarations(alloc, decls) catch @panic("out of memory");
    defer alloc.free(scoped);
    for (scoped) |decl| {
        nodes.put(decl, {}) catch @panic("out of memory");
        if (decl.data == .namespace_decl) {
            collectNamespaceDeclNodes(alloc, decl.data.namespace_decl.decls, nodes, visited);
        }
    }
}

fn sourceReadyToFlush(
    self: *Lowering,
    src: []const u8,
    unclaimed_sources: *const std.StringHashMap(void),
    deferred_sources: *const std.StringHashMap(void),
) bool {
    if (self.active_scan_sources.contains(src)) return false;
    var deps = std.StringHashMap(void).init(self.alloc);
    defer deps.deinit();
    if (collectReachableModules(self, src, null, &deps)) return false;
    var it = deps.keyIterator();
    while (it.next()) |dep_ptr| {
        const dep = dep_ptr.*;
        if (unclaimed_sources.contains(dep) or deferred_sources.contains(dep)) return false;
    }
    return true;
}

/// True when `ns_decls` cannot finish ahead of `remaining` or `outer_unclaimed`
/// because a reachable dependency still has unclaimed declarations outside
/// `ns_decls`, already-deferred declarations, or unfinished declarations in
/// `local_decls` that cannot flush yet.
fn namespaceWaitsOnRemaining(
    self: *Lowering,
    ns_decls: []const *Node,
    local_decls: []const *const Node,
    remaining: []const *const Node,
    outer_unclaimed: []const *const Node,
    reachable: *const std.StringHashMap(void),
) bool {
    if (reachable.count() == 0) return false;
    var deferred_sources = collectDeferredSources(self);
    defer deferred_sources.deinit();
    if (deferred_sources.count() > 0) {
        var it = reachable.keyIterator();
        while (it.next()) |mod_ptr| {
            if (deferred_sources.contains(mod_ptr.*)) return true;
        }
    }

    var ns_nodes: ?std.AutoHashMap(*const Node, void) = null;
    defer if (ns_nodes) |*map| map.deinit();
    for ([_][]const *const Node{ outer_unclaimed, remaining }) |list| {
        for (list) |rem_decl| {
            if (rem_decl.data != .namespace_decl and self.scanned_decls.contains(rem_decl)) continue;
            const src = canonicalScanSource(self, rem_decl.source_file orelse self.main_file) orelse continue;
            if (!reachable.contains(src)) continue;
            if (ns_nodes == null) {
                var map = std.AutoHashMap(*const Node, void).init(self.alloc);
                var visited = ast.DeclLists.init(self.alloc);
                defer visited.deinit();
                collectNamespaceDeclNodes(self.alloc, ns_decls, &map, &visited);
                ns_nodes = map;
            }
            if (!ns_nodes.?.contains(rem_decl)) return true;
        }
    }

    if (local_decls.len == 0) return false;
    var unclaimed_sources = collectUnclaimedSources(self, remaining, outer_unclaimed);
    defer unclaimed_sources.deinit();
    if (unclaimed_sources.count() == 0) return false;

    var checked = std.StringHashMap(void).init(self.alloc);
    defer checked.deinit();
    for (local_decls) |decl| {
        const src = canonicalScanSource(self, decl.source_file) orelse continue;
        if (!reachable.contains(src) or self.active_scan_sources.contains(src)) continue;
        const gop = checked.getOrPut(src) catch @panic("out of memory");
        if (gop.found_existing) continue;
        if (!sourceReadyToFlush(self, src, &unclaimed_sources, &deferred_sources)) return true;
    }
    return false;
}

/// Finish already-claimed declarations from acyclic dependencies reachable by
/// the upcoming namespace once neither they nor any transitive dependency still
/// has unclaimed or deferred declarations.
fn flushReadyDependencies(
    self: *Lowering,
    local_decls: *std.ArrayListUnmanaged(*const Node),
    remaining: []const *const Node,
    outer_unclaimed: []const *const Node,
    reachable: *const std.StringHashMap(void),
) void {
    if (local_decls.items.len == 0 or reachable.count() == 0) return;
    var unclaimed_sources = collectUnclaimedSources(self, remaining, outer_unclaimed);
    defer unclaimed_sources.deinit();
    var deferred_sources = collectDeferredSources(self);
    defer deferred_sources.deinit();
    var flushable = std.StringHashMap(bool).init(self.alloc);
    defer flushable.deinit();
    var ready: std.ArrayListUnmanaged(*const Node) = .empty;
    defer ready.deinit(self.alloc);
    var keep: usize = 0;
    for (local_decls.items) |decl| {
        const can_flush = blk: {
            const src = canonicalScanSource(self, decl.source_file) orelse break :blk false;
            if (!reachable.contains(src) or self.active_scan_sources.contains(src)) break :blk false;
            const gop = flushable.getOrPut(src) catch @panic("out of memory");
            if (!gop.found_existing) {
                gop.value_ptr.* = sourceReadyToFlush(self, src, &unclaimed_sources, &deferred_sources);
            }
            break :blk gop.value_ptr.*;
        };
        if (can_flush) {
            ready.append(self.alloc, decl) catch @panic("out of memory");
        } else {
            local_decls.items[keep] = decl;
            keep += 1;
        }
    }
    local_decls.items.len = keep;
    if (ready.items.len > 0) finishScannedDecls(self, ready.items);
}

fn isTemplateParamName(type_params: []const program_index_mod.TemplateParam, name: []const u8) bool {
    for (type_params) |tp| {
        if (std.mem.eql(u8, tp.name, name)) return true;
    }
    return false;
}

fn isFnParamName(fd: *const ast.FnDecl, name: []const u8) bool {
    for (fd.type_params) |tp| {
        if (std.mem.eql(u8, tp.name, name)) return true;
    }
    for (fd.params) |p| {
        if (std.mem.eql(u8, p.name, name)) return true;
    }
    return false;
}

fn exprUsesTemplateParam(node: *const Node, type_params: []const program_index_mod.TemplateParam) bool {
    if (type_params.len == 0) return false;
    return switch (node.data) {
        .identifier => |id| isTemplateParamName(type_params, id.name),
        .type_expr => |te| isTemplateParamName(type_params, te.name),
        .binary_op => |b| exprUsesTemplateParam(b.lhs, type_params) or exprUsesTemplateParam(b.rhs, type_params),
        .unary_op => |u| exprUsesTemplateParam(u.operand, type_params),
        .field_access => |fa| exprUsesTemplateParam(fa.object, type_params),
        .index_expr => |ie| exprUsesTemplateParam(ie.object, type_params) or exprUsesTemplateParam(ie.index, type_params),
        .call => |cl| blk: {
            if (exprUsesTemplateParam(cl.callee, type_params)) break :blk true;
            for (cl.args) |arg| if (exprUsesTemplateParam(arg, type_params)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn qualifiedTypeLeafReady(self: *Lowering, path: []const u8, src: []const u8, raw: bool) bool {
    return switch (self.qualifiedMemberVerdictFrom(path, src)) {
        .selected => |sel| blk: {
            const env = self.program_index.declaration(sel.author.id).environment orelse break :blk false;
            break :blk switch (self.selectNominalLeaf(sel.member, env, raw)) {
                .resolved => true,
                .pending, .forward, .undeclared, .not_visible, .private_elsewhere, .not_a_type, .ambiguous => false,
            };
        },
        .missing, .ambiguous, .not_qualified => false,
    };
}

fn qualifiedOrBareTypeLeafReady(self: *Lowering, name: []const u8, src: []const u8, raw: bool) bool {
    if (std.mem.indexOfScalar(u8, name, '.') != null) {
        return qualifiedTypeLeafReady(self, name, src, raw);
    }
    return bareTypeLeafReady(self, name, src, raw);
}

fn followAliasedStructDeclPure(
    self: *Lowering,
    author: resolver_mod.RawAuthor,
    depth: u8,
) ?*const ast.StructDecl {
    if (depth > 32) return null;
    if (structDeclOfRaw(author.raw)) |sd| return sd;
    if (author.raw != .const_decl) return null;
    const cd = author.raw.const_decl;
    const next: resolver_mod.RawAuthor = switch (cd.value.data) {
        .identifier => |id| blk: {
            const env = self.program_index.declaration(author.id).environment orelse return null;
            var res = self.resolver();
            const set = res.collectVisibleAuthors(id.name, env, .user_bare_flat);
            defer if (set.flat.len > 0) self.alloc.free(set.flat);
            break :blk set.own orelse (if (set.flat.len == 1) set.flat[0] else return null);
        },
        .field_access => blk: {
            const path = self.qualifiedTypeName(cd.value) orelse return null;
            defer self.alloc.free(path);
            break :blk switch (self.qualifiedMemberVerdictFrom(path, author.source)) {
                .selected => |sel| sel.author,
                .missing, .ambiguous, .not_qualified => return null,
            };
        },
        else => return null,
    };
    return followAliasedStructDeclPure(self, next, depth + 1);
}

fn registeredStructTemplateForHead(
    self: *Lowering,
    name: []const u8,
    qualified_path: ?[]const u8,
    is_qualified: bool,
) ?program_index_mod.StructTemplate {
    if (is_qualified) {
        const path = qualified_path orelse return null;
        const sel = switch (self.qualifiedMemberVerdict(path)) {
            .selected => |s| s,
            .missing, .ambiguous, .not_qualified => return null,
        };
        const sd = structDeclOfRaw(sel.author.raw) orelse return null;
        if (!std.mem.eql(u8, sd.name, name) or sd.type_params.len == 0) return null;
        return self.program_index.forRef(.struct_template, .{ .struct_decl = sd });
    }
    if (self.current_source_file) |from| {
        if (self.program_index.decl_table != null and self.program_index.flat_import_graph != null) {
            if (self.environmentForSource(from)) |env| {
                var res_walk = self.resolver();
                const set = res_walk.collectVisibleAuthors(name, env, .user_bare_flat);
                defer if (set.flat.len > 0) self.alloc.free(set.flat);
                const author = set.own orelse (if (set.flat.len == 1) set.flat[0] else null);
                if (author) |a| {
                    if (a.raw == .const_decl and
                        (a.raw.const_decl.value.data == .identifier or a.raw.const_decl.value.data == .field_access))
                    {
                        const sd = followAliasedStructDeclPure(self, a, 0) orelse return null;
                        if (sd.type_params.len == 0) return null;
                        return self.program_index.forRef(.struct_template, .{ .struct_decl = sd });
                    }
                }
            }
        }
    }
    const tmpl = self.program_index.lookup(.struct_template, name) orelse return null;
    switch (self.selectHeadType(name, false)) {
        .proceed, .resolved => {},
        .ambiguous, .not_visible, .not_a_type => return null,
    }
    if (self.bareVisibleStructDecl(name)) |v| {
        return self.program_index.forRef(.struct_template, .{ .struct_decl = v.sd });
    }
    return tmpl;
}

fn valueParamArgReady(self: *Lowering, arg_node: *const Node, type_name: ?[]const u8) bool {
    const tn_canon: ?[]const u8 = if (type_name) |tn| self.canonicalIntConstraintName(tn) else null;
    if (tn_canon) |tn| {
        if (std.mem.eql(u8, tn, "u32")) {
            return program_index_mod.foldDimU32(arg_node, self, 0) == .ok;
        }
    }
    const v = switch (program_index_mod.foldCount(arg_node, self)) {
        .int => |iv| iv,
        .non_integral, .not_const => return false,
    };
    if (tn_canon) |tn| {
        if (program_index_mod.intTypeRange(tn)) |r| {
            if (v < r.min or v > r.max) return false;
        }
    }
    return std.math.cast(i64, v) != null;
}

fn typeConstructorArgsReady(
    self: *Lowering,
    head: []const u8,
    args: []const *const Node,
    source: ?[]const u8,
    type_params: []const program_index_mod.TemplateParam,
) bool {
    if (args.len != contracts.constructor_arity) return false;
    if (std.mem.eql(u8, head, contracts.vector_head)) {
        const lane_ready = exprUsesTemplateParam(args[0], type_params) or
            program_index_mod.foldDimU32(args[0], self, 1) == .ok;
        return lane_ready and callAliasTypeArgReady(self, args[1], source, type_params);
    }
    if (std.mem.eql(u8, head, contracts.array_head)) {
        const len_ready = exprUsesTemplateParam(args[0], type_params) or
            program_index_mod.foldDimU32(args[0], self, 0) == .ok;
        return len_ready and callAliasTypeArgReady(self, args[1], source, type_params);
    }
    if (std.mem.eql(u8, head, contracts.slice_head)) {
        return callAliasTypeArgReady(self, args[0], source, type_params) and
            callAliasTypeArgReady(self, args[1], source, type_params);
    }
    if (std.mem.eql(u8, head, contracts.int_head)) {
        const width_ready = exprUsesTemplateParam(args[0], type_params) or
            switch (program_index_mod.foldDimU32(args[0], self, 1)) {
                .ok => |n| n <= types.max_int_width,
                else => false,
            };
        const sign_ready = args[1].data == .enum_literal and
            (std.mem.eql(u8, args[1].data.enum_literal.name, "signed") or
                std.mem.eql(u8, args[1].data.enum_literal.name, "unsigned"));
        return width_ready and sign_ready;
    }
    return false;
}

fn genericStructArgListReady(
    self: *Lowering,
    tmpl: *const program_index_mod.StructTemplate,
    args: []const *const Node,
    source: ?[]const u8,
    outer_type_params: []const program_index_mod.TemplateParam,
) bool {
    for (tmpl.type_params, 0..) |tp, i| {
        if (i >= args.len) break;
        if (tp.is_variadic) {
            for (args[i..]) |a| {
                if (!callAliasTypeArgReady(self, a, source, outer_type_params)) return false;
            }
            break;
        }
        if (tp.is_type_param) {
            if (!callAliasTypeArgReady(self, args[i], source, outer_type_params)) return false;
        } else if (!exprUsesTemplateParam(args[i], outer_type_params) and
            !valueParamArgReady(self, args[i], tp.value_type))
        {
            return false;
        }
    }
    return true;
}

fn genericStructReady(
    self: *Lowering,
    tmpl: *const program_index_mod.StructTemplate,
    args: []const *const Node,
    source: ?[]const u8,
) bool {
    if (!genericStructArgListReady(self, tmpl, args, source, &.{})) return false;
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    self.setCurrentSourceFile(tmpl.source_file);
    for (tmpl.field_type_nodes) |maybe_ft| {
        const ft = maybe_ft orelse continue;
        if (!callAliasTypeArgReady(self, ft, tmpl.source_file, tmpl.type_params)) return false;
    }
    return true;
}

fn callAliasTypeArgReady(
    self: *Lowering,
    node: *const Node,
    source: ?[]const u8,
    type_params: []const program_index_mod.TemplateParam,
) bool {
    const src = source orelse self.main_file orelse return true;
    switch (node.data) {
        .spread_expr => return false,
        .unary_op => |uop| {
            if (uop.op != .address_of) return true;
            return callAliasTypeArgReady(self, uop.operand, source, type_params);
        },
        .type_expr => |te| {
            if (te.is_generic or te.is_this or isTemplateParamName(type_params, te.name)) return true;
            return qualifiedOrBareTypeLeafReady(self, te.name, src, te.is_raw);
        },
        .identifier => |id| {
            if (isTemplateParamName(type_params, id.name)) return true;
            return qualifiedOrBareTypeLeafReady(self, id.name, src, id.is_raw);
        },
        .field_access => |fa| {
            const path = self.qualifiedTypeName(node) orelse return false;
            defer self.alloc.free(path);
            return qualifiedTypeLeafReady(self, path, src, fa.field_is_raw);
        },
        .pointer_type_expr => |p| return callAliasTypeArgReady(self, p.pointee_type, source, type_params),
        .many_pointer_type_expr => |m| return callAliasTypeArgReady(self, m.element_type, source, type_params),
        .slice_type_expr => |s| return callAliasTypeArgReady(self, s.element_type, source, type_params),
        .optional_type_expr => |o| return callAliasTypeArgReady(self, o.inner_type, source, type_params),
        .array_type_expr => |a| {
            const len_node = a.length orelse return false;
            const len_ready = exprUsesTemplateParam(len_node, type_params) or
                program_index_mod.foldDimU32(len_node, self, 0) == .ok;
            return len_ready and callAliasTypeArgReady(self, a.element_type, source, type_params);
        },
        .tuple_type_expr => |tt| {
            for (tt.field_types) |ft| if (!callAliasTypeArgReady(self, ft, source, type_params)) return false;
            return true;
        },
        .return_type_expr => |rt| {
            for (rt.field_types) |ft| if (!callAliasTypeArgReady(self, ft, source, type_params)) return false;
            return true;
        },
        .closure_type_expr => |ct| {
            if (ct.pack_name != null) return false;
            for (ct.param_types) |pt| if (!callAliasTypeArgReady(self, pt, source, type_params)) return false;
            if (ct.return_type) |r| return callAliasTypeArgReady(self, r, source, type_params);
            return true;
        },
        .function_type_expr => |ft| {
            for (ft.param_types) |pt| if (!callAliasTypeArgReady(self, pt, source, type_params)) return false;
            if (ft.return_type) |r| return callAliasTypeArgReady(self, r, source, type_params);
            return true;
        },
        .parameterized_type_expr => |*pt| {
            const pt_qualified = std.mem.indexOfScalar(u8, pt.name, '.') != null;
            const base = if (std.mem.lastIndexOfScalar(u8, pt.name, '.')) |dot| pt.name[dot + 1 ..] else pt.name;
            if (!pt_qualified and !pt.is_raw and contracts.isTypeConstructor(base)) {
                return typeConstructorArgsReady(self, base, pt.args, source, type_params);
            }
            const tmpl = registeredStructTemplateForHead(self, base, if (pt_qualified) pt.name else null, pt_qualified) orelse return false;
            return genericStructArgListReady(self, &tmpl, pt.args, source, type_params);
        },
        .call => |*cl| {
            const head_qualified = cl.callee.data == .field_access;
            const name: []const u8 = switch (cl.callee.data) {
                .identifier => |id| id.name,
                .field_access => |fa| fa.field,
                else => return false,
            };
            if (!head_qualified and contracts.isTypeConstructor(name)) {
                return typeConstructorArgsReady(self, name, cl.args, source, type_params);
            }
            const qpath: ?[]const u8 = if (head_qualified) self.qualifiedTypeName(cl.callee) else null;
            defer if (qpath) |p| self.alloc.free(p);
            const tmpl = registeredStructTemplateForHead(self, name, qpath, head_qualified) orelse return false;
            return genericStructArgListReady(self, &tmpl, cl.args, source, type_params);
        },
        else => return typeNodeLeavesReady(self, node, source),
    }
}

fn registeredFunctionDecl(self: *Lowering, fd: *const ast.FnDecl) bool {
    if (self.declFuncId(fd) != null) return true;
    if (self.program_index.forRef(.function, .{ .fn_decl = fd }) != null) return true;
    if (self.declIdOf(.{ .fn_decl = fd })) |id| {
        if (self.program_index.declaration(id).node) |node| {
            if (self.scanned_decls.contains(node)) return true;
        }
    }
    return false;
}

fn headFnVisiblePure(self: *Lowering, name: []const u8) bool {
    const from = self.current_source_file orelse return true;
    if (self.scope) |s| if (s.lookupFn(name) != null) return true;
    if (self.program_index.decl_table == null or self.program_index.flat_import_graph == null) return true;
    if (self.flatFnAuthorAmbiguous(name, from)) return false;
    return self.flatFnAuthorVisible(name, from);
}

fn comptimeValueArgReady(self: *Lowering, arg: *const Node) bool {
    return switch (arg.data) {
        .int_literal, .float_literal, .bool_literal, .string_literal, .char_literal, .enum_literal, .null_literal => true,
        else => program_index_mod.foldCount(arg, self) == .int,
    };
}

fn qualifiedTypeLeafPending(self: *Lowering, path: []const u8, src: []const u8, raw: bool) bool {
    const sel = switch (self.qualifiedMemberVerdictFrom(path, src)) {
        .selected => |s| s,
        .missing, .ambiguous, .not_qualified => return false,
    };
    if (structDeclOfRaw(sel.author.raw)) |sd| {
        if (sd.type_params.len > 0) {
            return self.program_index.forRef(.struct_template, .{ .struct_decl = sd }) == null;
        }
    }
    const env = self.program_index.declaration(sel.author.id).environment orelse return false;
    return switch (self.selectNominalLeaf(sel.member, env, raw)) {
        .forward, .pending => true,
        else => false,
    };
}

fn bodyHasUnregisteredTypeLeaf(self: *Lowering, node: *const Node, env: imports.EnvironmentId, fd: *const ast.FnDecl) bool {
    const src = self.program_index.declarations().environment(env).source;
    switch (node.data) {
        .type_expr => |te| {
            if (!te.is_generic and !te.is_this and !isFnParamName(fd, te.name)) {
                if (std.mem.indexOfScalar(u8, te.name, '.') != null) {
                    if (qualifiedTypeLeafPending(self, te.name, src, te.is_raw)) return true;
                } else if (registeredStructTemplateForHead(self, te.name, null, false) == null) {
                    switch (self.selectNominalLeaf(te.name, env, te.is_raw)) {
                        .forward, .pending => return true,
                        else => {},
                    }
                }
            }
            for (te.protocol_constraints) |c| if (bodyHasUnregisteredTypeLeaf(self, c, env, fd)) return true;
            return false;
        },
        .identifier => |id| {
            if (isFnParamName(fd, id.name) or registeredStructTemplateForHead(self, id.name, null, false) != null) return false;
            return switch (self.selectNominalLeaf(id.name, env, id.is_raw)) {
                .forward, .pending => true,
                else => false,
            };
        },
        .field_access => |fa| {
            if (self.qualifiedTypeName(node)) |path| {
                defer self.alloc.free(path);
                if (qualifiedTypeLeafPending(self, path, src, fa.field_is_raw)) return true;
            }
            return bodyHasUnregisteredTypeLeaf(self, fa.object, env, fd);
        },
        .namespace_decl => return false,
        inline else => |payload| return bodyValueHasUnregisteredTypeLeaf(self, @TypeOf(payload), payload, env, fd),
    }
}

fn bodyValueHasUnregisteredTypeLeaf(self: *Lowering, comptime T: type, v: T, env: imports.EnvironmentId, fd: *const ast.FnDecl) bool {
    if (comptime !ast.holdsNode(T)) return false;
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .one => bodyHasUnregisteredTypeLeaf(self, v, env, fd),
            .slice => blk: {
                for (v) |elem| if (bodyValueHasUnregisteredTypeLeaf(self, p.child, elem, env, fd)) break :blk true;
                break :blk false;
            },
            else => false,
        },
        .optional => |o| if (v) |inner| bodyValueHasUnregisteredTypeLeaf(self, o.child, inner, env, fd) else false,
        .@"struct" => |s| blk: {
            inline for (s.fields) |f| {
                if (comptime ast.holdsNode(f.type)) {
                    if (bodyValueHasUnregisteredTypeLeaf(self, f.type, @field(v, f.name), env, fd)) break :blk true;
                }
            }
            break :blk false;
        },
        .@"union" => switch (v) {
            inline else => |payload| bodyValueHasUnregisteredTypeLeaf(self, @TypeOf(payload), payload, env, fd),
        },
        else => false,
    };
}

fn typeFnReady(
    self: *Lowering,
    fd: *const ast.FnDecl,
    args: []const *const Node,
    source: ?[]const u8,
) bool {
    if (fd.type_params.len > 0) {
        for (fd.type_params, 0..) |tp, i| {
            if (i >= args.len) break;
            const is_type_param = if (tp.constraint.data == .type_expr)
                tp.constraint.data.type_expr.namesKind()
            else
                true;
            if (is_type_param) {
                if (!callAliasTypeArgReady(self, args[i], source, &.{})) return false;
            } else {
                const vp_type: ?[]const u8 = if (tp.constraint.data == .type_expr) tp.constraint.data.type_expr.name else null;
                if (!valueParamArgReady(self, args[i], vp_type)) return false;
            }
        }
    } else {
        for (args, 0..) |arg, i| {
            if (i < fd.params.len and
                fd.params[i].type_expr.data == .type_expr and
                fd.params[i].type_expr.data.type_expr.namesKind())
            {
                if (!callAliasTypeArgReady(self, arg, source, &.{})) return false;
            } else if (!comptimeValueArgReady(self, arg)) {
                return false;
            }
        }
    }
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    self.setFunctionContext(fd);
    const fn_env = self.current_environment orelse return true;
    return !bodyHasUnregisteredTypeLeaf(self, fd.body, fn_env, fd);
}

/// True when a call- or parameterized-type const alias can bind during a
/// cyclic namespace's primary loop without hitting unregistered outer types
/// or diagnosing deferred declarations.
fn callOrParamTypeAliasReady(self: *Lowering, decl: *const Node) bool {
    if (decl.data != .const_decl) return false;
    const cd = decl.data.const_decl;
    const source = decl.source_file orelse self.current_source_file orelse self.main_file;
    switch (cd.value.data) {
        .call => |*call_data| {
            const head_qualified = call_data.callee.data == .field_access;
            const name: []const u8 = switch (call_data.callee.data) {
                .identifier => |id| id.name,
                .field_access => |fa| fa.field,
                else => return false,
            };
            if (!head_qualified and contracts.isTypeConstructor(name)) {
                return typeConstructorArgsReady(self, name, call_data.args, source, &.{});
            }
            const qualified_path: ?[]const u8 = if (head_qualified)
                self.qualifiedTypeName(call_data.callee)
            else
                null;
            defer if (qualified_path) |path| self.alloc.free(path);
            if (registeredStructTemplateForHead(self, name, qualified_path, head_qualified)) |tmpl| {
                return genericStructReady(self, &tmpl, call_data.args, source);
            }
            if (qualified_path) |path| {
                const sel = switch (self.qualifiedMemberVerdict(path)) {
                    .selected => |s| s,
                    .missing, .ambiguous, .not_qualified => return false,
                };
                const fd = self.selectedFunction(sel) orelse return false;
                if (!fnReturnsTypeValue(fd)) return false;
                const scanned = registeredFunctionDecl(self, fd) or
                    (if (self.program_index.declaration(sel.author.id).node) |n| self.scanned_decls.contains(n) else false);
                if (!scanned) return false;
                return typeFnReady(self, fd, call_data.args, source);
            }
            const fd = self.program_index.lookup(.function, name) orelse return false;
            if (!fnReturnsTypeValue(fd)) return false;
            if (fd.type_params.len > 0 and !headFnVisiblePure(self, name)) return false;
            return typeFnReady(self, fd, call_data.args, source);
        },
        .parameterized_type_expr => |*pt| {
            const pt_qualified = std.mem.indexOfScalar(u8, pt.name, '.') != null;
            const base_name = if (std.mem.lastIndexOfScalar(u8, pt.name, '.')) |dot| pt.name[dot + 1 ..] else pt.name;
            if (!pt_qualified and !pt.is_raw and contracts.isTypeConstructor(base_name)) {
                return typeConstructorArgsReady(self, base_name, pt.args, source, &.{});
            }
            if (registeredStructTemplateForHead(self, base_name, if (pt_qualified) pt.name else null, pt_qualified)) |tmpl| {
                return genericStructReady(self, &tmpl, pt.args, source);
            }
            if (!pt_qualified and !pt.is_raw and (std.mem.eql(u8, base_name, "@pointeeType") or std.mem.eql(u8, base_name, "@envType"))) {
                return pt.args.len == 1 and callAliasTypeArgReady(self, pt.args[0], source, &.{});
            }
            if (pt_qualified) {
                const sel = switch (self.qualifiedMemberVerdict(pt.name)) {
                    .selected => |s| s,
                    .missing, .ambiguous, .not_qualified => return false,
                };
                const fd = self.selectedFunction(sel) orelse return false;
                if (fd.type_params.len == 0 or !fnReturnsTypeValue(fd)) return false;
                const scanned = registeredFunctionDecl(self, fd) or
                    (if (self.program_index.declaration(sel.author.id).node) |n| self.scanned_decls.contains(n) else false);
                if (!scanned) return false;
                return typeFnReady(self, fd, pt.args, source);
            }
            const fd = self.visibleTypeFnHead(base_name) orelse return false;
            if (fd.type_params.len == 0 or !fnReturnsTypeValue(fd)) return false;
            if (!registeredFunctionDecl(self, fd) or !headFnVisiblePure(self, base_name)) return false;
            return typeFnReady(self, fd, pt.args, source);
        },
        else => return false,
    }
}

fn registerCallOrParamTypeAlias(self: *Lowering, decl: *const Node) void {
    if (decl.data != .const_decl) return;
    const cd = decl.data.const_decl;
    // Generic struct instantiation (`Vec3 :: Vec(3, f32)`) parses as `.call`.
    if (cd.value.data == .call) {
        const call_data = &cd.value.data.call;
        const head_qualified = call_data.callee.data == .field_access;
        const callee_name: ?[]const u8 = switch (call_data.callee.data) {
            .identifier => |id| id.name,
            .field_access => |fa| fa.field,
            else => null,
        };
        const qualified_path: ?[]const u8 = if (head_qualified)
            self.qualifiedTypeName(call_data.callee)
        else
            null;
        defer if (qualified_path) |path| self.alloc.free(path);
        const selected_fd: ?*const ast.FnDecl = if (qualified_path) |path|
            self.qualifiedFnMember(path)
        else if (callee_name) |name|
            self.program_index.lookup(.function, name)
        else
            null;
        // `E :: f(...)` where `f` is a non-generic fn returning `Type`
        // (a comptime type constructor): comptime-evaluate the call and bind
        // `E` as an alias to the result. Poison on failure so `E.x` gets a
        // follow-on instead of a silent default.
        if (selected_fd) |fd| {
            if (fd.type_params.len == 0 and fnReturnsTypeValue(fd)) {
                // Keep the already-minted type when reached again through
                // another import edge; evaluating twice defines it twice.
                const ref: imports.RawDeclRef = .{ .const_decl = &decl.data.const_decl };
                if (self.program_index.forRef(.type_alias, ref)) |minted| {
                    if (minted != .unresolved) return;
                }
                const tid = self.evalComptimeType(cd.value) orelse TypeId.unresolved;
                self.putTypeAlias(self.declId(ref, decl.source_file), cd.name, tid);
                return;
            }
        }
        // A namespaced callee is an explicit qualified reach, exempt from the
        // bare-head visibility gate.
        if (callee_name) |name| {
            const ref: imports.RawDeclRef = .{ .const_decl = &decl.data.const_decl };
            switch (self.selectGenericStructCallee(call_data.callee, call_data.callee.span)) {
                .template => |t| {
                    const errors_before = errorCount(self);
                    self.registerGenericStructAlias(&decl.data.const_decl, &t, call_data.args);
                    if (self.program_index.forRef(.type_alias, ref) == null and
                        !self.expansion.awaiting() and errorCount(self) > errors_before)
                    {
                        self.putTypeAlias(self.declId(ref, decl.source_file), cd.name, .unresolved);
                    }
                },
                .poisoned => self.putTypeAlias(self.declId(ref, decl.source_file), cd.name, .unresolved),
                .not_generic => {
                    if (contracts.isTypeConstructor(name)) {
                        const result_ty = self.resolveTypeCallWithBindings(call_data);
                        if (result_ty != .void) {
                            self.putTypeAlias(self.declId(ref, decl.source_file), cd.name, result_ty);
                        }
                    } else if (selected_fd) |fd| {
                        if (fd.type_params.len > 0 and fnReturnsTypeValue(fd)) {
                            if (!head_qualified and self.headFnLeak(name, call_data.callee.span)) {
                                self.putTypeAlias(self.declId(ref, decl.source_file), cd.name, .unresolved);
                            } else if (self.instantiateTypeFunction(cd.name, name, fd, call_data.args)) |result_ty| {
                                self.putTypeAlias(self.declId(ref, decl.source_file), cd.name, result_ty);
                            }
                        }
                    }
                },
            }
        }
    } else if (cd.value.data == .parameterized_type_expr) {
        const pt = &cd.value.data.parameterized_type_expr;
        const base_name = if (std.mem.lastIndexOfScalar(u8, pt.name, '.')) |dot| pt.name[dot + 1 ..] else pt.name;
        const pt_qualified = std.mem.indexOfScalar(u8, pt.name, '.') != null;
        const ref: imports.RawDeclRef = .{ .const_decl = &decl.data.const_decl };
        switch (self.selectGenericStructHead(base_name, if (pt_qualified) pt.name else null, pt_qualified, cd.value.span)) {
            .template => |t| {
                const errors_before = errorCount(self);
                self.registerGenericStructAlias(&decl.data.const_decl, &t, pt.args);
                if (self.program_index.forRef(.type_alias, ref) == null and
                    !self.expansion.awaiting() and errorCount(self) > errors_before)
                {
                    self.putTypeAlias(self.declId(ref, decl.source_file), cd.name, .unresolved);
                }
            },
            .poisoned => self.putTypeAlias(self.declId(ref, decl.source_file), cd.name, .unresolved),
            .not_generic => {
                // Builtin parameterized type (`@Vector(N, T)` etc.) resolves
                // via type_bridge so expression position can `const_type`.
                const errors_before = errorCount(self);
                const result_ty = self.resolveParameterizedWithBindings(pt, cd.value.span);
                if (result_ty != .void and result_ty != .unresolved) {
                    self.putTypeAlias(self.declId(ref, decl.source_file), cd.name, result_ty);
                } else if (result_ty == .unresolved and !self.expansion.awaiting() and errorCount(self) > errors_before) {
                    self.putTypeAlias(self.declId(ref, decl.source_file), cd.name, .unresolved);
                }
            },
        }
    }
}

fn finishScannedDecls(self: *Lowering, decls: []const *const Node) void {
    self.resolveForwardIdentifierAliases(decls);
    resolveCompositeAliases(self, decls);
    // Retry only impls that could not be registered in declaration order
    // (notably a protocol/alias declared later). Successful registrations are
    // identity-marked and remain byte-for-byte in their original order.
    for (decls) |decl| {
        if (decl.data != .impl_block) continue;
        if (self.registered_protocol_impls.contains(&decl.data.impl_block)) continue;
        self.setDeclarationContext(decl);
        self.protocolResolver().registerImplBlock(&decl.data.impl_block, decl);
    }
    // Pass 1c: settle every juxtaposition a top-level initializer holds. Every
    // type and function this list declares is registered by now, and no global
    // initializer has been folded — so each brace group is already the
    // aggregate or the trailing block wherever a registration pass reads it.
    self.settleModuleJuxtapositions(decls);
    var deferred = std.ArrayList(DeferredDecl).empty;
    defer deferred.deinit(self.alloc);

    for (decls) |decl| {
        if (decl.data != .const_decl) continue;
        const cd = decl.data.const_decl;
        if (cd.type_annotation != null) continue;
        self.setDeclarationContext(decl);
        switch (cd.value.data) {
            .struct_literal => {
                const ty = self.inferExprType(cd.value);
                if (ty == .unresolved) {
                    deferred.append(self.alloc, .{ .decl = decl, .kind = .untyped_struct_const }) catch @panic("out of memory");
                    continue;
                }
                self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, .{ .value = cd.value, .ty = ty });
                continue;
            },
            .cast_expr => {},
            // A value member of a type (`Mode.b`, `S.K`, `i32.max`) is a compile-time constant.
            .field_access => |fa| {
                if (self.inferExprType(fa.object) != .type_value) continue;
                switch (self.inferExprType(cd.value)) {
                    .unresolved, .type_value => continue,
                    else => {},
                }
            },
            else => continue,
        }
        self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, .{ .value = cd.value, .ty = self.inferExprType(cd.value) });
    }
    // Pass 2: registrations that resolve a top-level type annotation run
    // after the alias fixpoint, so a forward identifier alias used as the
    // annotation resolves to its target. Typed constants register first, so
    // an array constant or a global that names one reads its declared type
    // in either declaration order.
    for (decls) |decl| {
        if (decl.data != .const_decl) continue;
        const cd = &decl.data.const_decl;
        self.setDeclarationContext(decl);
        if (isInferredArrayAnnotation(cd.type_annotation) and isTypedModuleConstValue(cd.value)) {
            if (self.resolveDeclTypeAnnotationQuiet(cd.type_annotation.?, cd.value) == .unresolved) {
                deferred.append(self.alloc, .{ .decl = decl, .kind = .typed_inferred_const }) catch @panic("out of memory");
                continue;
            }
        }
        self.registerTypedModuleConst(cd);
    }
    for (decls) |decl| {
        self.setDeclarationContext(decl);
        switch (decl.data) {
            .var_decl => |*vd| {
                if (isInferredArrayAnnotation(vd.type_annotation) and self.resolveDeclTypeAnnotationQuiet(vd.type_annotation.?, vd.value) == .unresolved) {
                    deferred.append(self.alloc, .{ .decl = decl, .kind = .typed_inferred_global }) catch @panic("out of memory");
                } else if (vd.type_annotation == null and isInferredArrayValue(vd.value) and inferExprTypeQuiet(self, vd.value.?) == .unresolved) {
                    deferred.append(self.alloc, .{ .decl = decl, .kind = .untyped_inferred_global }) catch @panic("out of memory");
                } else {
                    self.registerTopLevelGlobal(vd);
                }
            },
            // The STABLE AST field pointer, never the switch-capture copy:
            // `&cd` is a per-iteration stack temporary, so every declaration
            // in the loop would address the same identity.
            .const_decl => |cd| if (cd.value.data == .array_literal) {
                if (!self.registerComptimeTypeList(&decl.data.const_decl)) {
                    if (resolveConstArrayTypeQuiet(self, &decl.data.const_decl) == .unresolved) {
                        deferred.append(self.alloc, .{ .decl = decl, .kind = .array_const }) catch @panic("out of memory");
                    } else {
                        self.registerConstArrayGlobal(&decl.data.const_decl);
                    }
                }
            } else if (cd.value.data == .struct_literal) {
                if (!hasDeferredDecl(deferred.items, decl)) {
                    self.registerComptimeTypeListAlias(&decl.data.const_decl);
                    self.maybeRegisterConstStructGlobal(&decl.data.const_decl);
                }
            } else if (constHasStorage(&decl.data.const_decl)) {
                if (!hasDeferredDecl(deferred.items, decl)) {
                    registerConstScalarGlobal(self, &decl.data.const_decl);
                }
            } else if (!hasDeferredDecl(deferred.items, decl)) {
                self.registerComptimeTypeListAlias(&decl.data.const_decl);
            },
            else => {},
        }
    }
    if (deferred.items.len > 0) {
        var resolved_any = true;
        while (resolved_any) {
            resolved_any = false;
            registerConstAliases(self, decls);
            for (deferred.items) |*entry| {
                if (entry.done) continue;
                self.setDeclarationContext(entry.decl);
                switch (entry.kind) {
                    .untyped_struct_const => {
                        const cd = &entry.decl.data.const_decl;
                        const ty = self.inferExprType(cd.value);
                        if (ty == .unresolved) continue;
                        self.putModuleConst(self.declId(.{ .const_decl = cd }, entry.decl.source_file), cd.name, .{ .value = cd.value, .ty = ty });
                        self.registerComptimeTypeListAlias(cd);
                        self.maybeRegisterConstStructGlobal(cd);
                        entry.done = true;
                        resolved_any = true;
                    },
                    .typed_inferred_const => {
                        const cd = &entry.decl.data.const_decl;
                        if (self.resolveDeclTypeAnnotationQuiet(cd.type_annotation.?, cd.value) == .unresolved) continue;
                        self.registerTypedModuleConst(cd);
                        if (cd.value.data == .struct_literal) {
                            self.registerComptimeTypeListAlias(cd);
                            self.maybeRegisterConstStructGlobal(cd);
                        } else if (constHasStorage(cd)) {
                            registerConstScalarGlobal(self, cd);
                        } else {
                            self.registerComptimeTypeListAlias(cd);
                        }
                        entry.done = true;
                        resolved_any = true;
                    },
                    .array_const => {
                        const cd = &entry.decl.data.const_decl;
                        if (resolveConstArrayTypeQuiet(self, cd) == .unresolved) continue;
                        self.registerConstArrayGlobal(cd);
                        entry.done = true;
                        resolved_any = true;
                    },
                    .typed_inferred_global => {
                        const vd = &entry.decl.data.var_decl;
                        if (self.resolveDeclTypeAnnotationQuiet(vd.type_annotation.?, vd.value) == .unresolved) continue;
                        self.registerTopLevelGlobal(vd);
                        entry.done = true;
                        resolved_any = true;
                    },
                    .untyped_inferred_global => {
                        const vd = &entry.decl.data.var_decl;
                        if (inferExprTypeQuiet(self, vd.value.?) == .unresolved) continue;
                        self.registerTopLevelGlobal(vd);
                        entry.done = true;
                        resolved_any = true;
                    },
                }
            }
        }
        finishUnresolvedDeferredDecls(self, deferred.items, decls);
    }
    refreshExpressionConstTypes(self, decls);
    var fields_registered = true;
    while (fields_registered) {
        fields_registered = false;
        registerConstAliases(self, decls);
        for (decls) |decl| {
            if (decl.data != .const_decl) continue;
            const cd = &decl.data.const_decl;
            if (cd.type_annotation != null) continue;
            const c = self.fieldCall(cd.value) orelse continue;
            self.setDeclarationContext(decl);
            const source = self.current_source_file orelse self.main_file orelse continue;
            if (self.sourceModuleConst(source, cd.name) != null) continue;
            const field = self.fieldProjection(c) orelse continue;
            self.putModuleConst(self.declId(.{ .const_decl = cd }, decl.source_file), cd.name, .{ .value = cd.value, .ty = field.ty });
            fields_registered = true;
        }
    }
    // Pass 2b: untyped consts whose RHS is a CONST-AGGREGATE leaf
    // (`L :: K.len`, `E :: K[1]`, `R :: LIT.r`) register with the count
    // placeholder so the folders reach them. Runs AFTER pass 2 so the
    // aggregate (array const / struct const) is registered regardless of
    // declaration order; gated on the receiver naming a const aggregate or a
    // comptime struct constant so a namespaced member (`F :: m.PI_ISH`) is
    // never mis-typed.
    for (decls) |decl| {
        if (decl.data != .const_decl) continue;
        const cd = decl.data.const_decl;
        if (cd.type_annotation != null) continue;
        self.setDeclarationContext(decl);
        const obj: *const Node = switch (cd.value.data) {
            .field_access => |fa| fa.object,
            .index_expr => |ie| ie.object,
            else => continue,
        };
        if (comptimeScalarType(self, cd.value)) |ty| {
            self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, .{ .value = cd.value, .ty = ty });
            continue;
        }
        if (obj.data != .identifier) continue;
        const recv = obj.data.identifier.name;
        const recv_is_agg = switch (self.selectModuleConst(recv)) {
            .resolved => |sel| !sel.info.poisoned and (sel.info.value.data == .array_literal or sel.info.value.data == .struct_literal),
            .own_opaque, .not_a_const, .ambiguous, .none => if (self.comptime_constants.get(recv)) |cv| cv == .struct_val else false,
        };
        if (!recv_is_agg) continue;
        self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, .{ .value = cd.value, .ty = .i64 });
    }
    registerValueConsts(self, decls);
    // Pass 2c: the const-alias fixpoint again. Its pass-0a' run can only see
    // the LITERAL consts pass 0 registers; an aggregate const (`C :: S{…}`,
    // `A :: .[…]`) does not reach `module_const_map` until pass 1/2, so an
    // alias of one (`D :: C`) has no registered target at that point. Re-running
    // here closes over those. Idempotent — the fixpoint skips a name already
    // registered — so aliases resolved in pass 0a' keep their exact binding.
    registerConstAliases(self, decls);
    // Indexed constants validate their operands after aggregate and alias registration.
    for (decls) |decl| {
        if (decl.data != .const_decl) continue;
        const cd = &decl.data.const_decl;
        if (cd.type_annotation == null or cd.value.data != .index_expr) continue;
        self.setDeclarationContext(decl);
        const id = self.declId(.{ .const_decl = cd }, decl.source_file);
        const info = self.program_index.get(.module_const, id) orelse continue;
        if (info.poisoned) continue;
        if (!validateTypedConstInit(self, cd, info.ty)) continue;
        const errors_before = errorCount(self);
        _ = self.numericConstValue(info, .{ .lowering = self, .frame = null });
        if (constantIndexOperand(self, cd.value, null)) continue;
        if (errorCount(self) == errors_before) {
            if (self.diagnostics) |d|
                d.addFmt(.err, cd.value.span, "constant '{s}' must be initialized by a compile-time constant", .{cd.name});
        }
    }
    for (decls) |decl| {
        const td = topLevelTypeDecl(decl) orelse continue;
        if (td != .@"struct") continue;
        self.setDeclarationContext(decl);
        self.refuseTypeMembers(td.@"struct");
    }
}

fn constantIndexOperand(self: *Lowering, node: *const Node, frame: ?*const lower.ConstFoldFrame) bool {
    return switch (node.data) {
        .array_literal, .struct_literal, .string_literal => true,
        .identifier => |id| switch (self.selectModuleConst(id.name)) {
            .resolved => |sel| constantIndexAuthor(self, id.name, sel, frame),
            .own_opaque, .not_a_const, .ambiguous, .none => false,
        },
        .field_access => |fa| blk: {
            if (self.qualifiedTypeName(fa.object)) |name| {
                defer self.alloc.free(name);
                if (self.selectQualifiedConst(name, fa.field)) |sel|
                    break :blk constantIndexAuthor(self, fa.field, sel, frame);
            }
            break :blk constantIndexOperand(self, fa.object, frame);
        },
        .index_expr => |ie| blk: {
            const ctx = lower.SourceConstCtx{ .lowering = self, .frame = frame };
            const index = program_index_mod.foldConstInt(ie.index, ctx) catch break :blk false;
            break :blk index != null and constantIndexOperand(self, ie.object, frame);
        },
        else => false,
    };
}

fn constantIndexAuthor(self: *Lowering, name: []const u8, sel: SelectedConst, parent: ?*const lower.ConstFoldFrame) bool {
    if (sel.info.poisoned) return false;
    if (lower.constFoldFrameContains(parent, name, sel.environment)) return false;
    const frame = lower.ConstFoldFrame{ .name = name, .environment = sel.environment, .parent = parent };
    const pin = self.pinConstValue(sel.info.value, sel.environment);
    defer pin.unpin();
    return constantIndexOperand(self, sel.info.value, &frame);
}

fn refreshExpressionConstTypes(self: *Lowering, decls: []const *const Node) void {
    if (!self.context_settled) {
        var needs_refresh = false;
        for (decls) |decl| {
            if (decl.data == .const_decl and decl.data.const_decl.type_annotation == null) {
                switch (decl.data.const_decl.value.data) {
                    .binary_op, .unary_op, .identifier, .field_access => {
                        needs_refresh = true;
                        break;
                    },
                    else => {},
                }
            }
        }
        if (needs_refresh) {
            const copy = self.alloc.dupe(*const Node, decls) catch @panic("out of memory");
            self.refreshed_constants.append(self.alloc, copy) catch @panic("out of memory");
        }
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (decls) |decl| {
            if (decl.data != .const_decl) continue;
            const cd = &decl.data.const_decl;
            if (cd.type_annotation != null) continue;
            switch (cd.value.data) {
                .binary_op, .unary_op, .identifier, .field_access => {},
                else => continue,
            }
            self.setDeclarationContext(decl);
            const sel = switch (self.selectModuleConst(cd.name)) {
                .resolved => |s| s,
                else => continue,
            };
            if (!self.isIntEx(sel.info.ty) and !isFloat(sel.info.ty)) continue;
            const ty = self.inferExprType(cd.value);
            if (typeCarriesUnresolved(&self.module.types, ty) or ty == sel.info.ty) continue;
            var info = sel.info;
            info.ty = ty;
            self.putModuleConst(self.declId(.{ .const_decl = cd }, decl.source_file), cd.name, info);
            changed = true;
        }
    }
}

/// Fixpoint: register every const whose RHS is a bare identifier or a
/// qualified member naming another module const (`B :: A`, `N :: m.COUNT`),
/// chains of any depth and any declaration order. The alias carries its
/// TARGET's type — the typer reads `ty`, so a placeholder would break `if B`
/// on a bool chain — while the stored value node stays the identifier, so
/// `emitModuleConst`'s expression arm lowers it through the target. Only a
/// target that IS a registered module const qualifies; an identifier naming a
/// type / function / global keeps its existing behavior. Each productive round
/// registers at least one new name, so the loop is bounded by the decl count
/// (no arbitrary round cap). An unresolvable or cyclic alias
/// simply never registers; a cycle is diagnosed by `followAliasChain` during
/// fn-alias registration and the use site still reports the unresolved name.
pub fn registerConstAliases(self: *Lowering, decls: []const *const Node) void {
    var changed = true;
    while (changed) {
        changed = false;
        for (decls) |decl| {
            if (decl.data != .const_decl) continue;
            const cd = decl.data.const_decl;
            if (cd.value.data != .identifier and cd.value.data != .field_access) continue;
            self.setDeclarationContext(decl);
            const declaration = self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file);
            if (self.program_index.get(.module_const, declaration) != null) continue;
            const target: program_index_mod.ModuleConstInfo = switch (cd.value.data) {
                .identifier => |id| switch (self.selectModuleConst(id.name)) {
                    .resolved => |selected| selected.info,
                    else => continue,
                },
                .field_access => blk: {
                    const from = decl.source_file orelse self.main_file orelse continue;
                    const path = self.qualifiedTypeName(cd.value) orelse continue;
                    defer self.alloc.free(path);
                    const sel = switch (self.qualifiedMemberVerdictFrom(path, from)) {
                        .selected => |s| s,
                        .not_qualified, .missing, .ambiguous => continue,
                    };
                    break :blk self.program_index.get(.module_const, sel.author.id) orelse continue;
                },
                else => unreachable,
            };
            self.putModuleConst(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, .{ .value = cd.value, .ty = target.ty, .poisoned = target.poisoned });
            changed = true;
        }
    }
}

/// Fixpoint over the untyped consts whose initializer calls a function
/// returning a value (`X :: f(1)`), reads a type's value member (`M :: S.K`)
/// or reads a member or element of a value (`L :: @typeInfo(T).array.len`,
/// `B :: f().b`), and the aliases naming them. Each registers once its type
/// resolves, so one typed through another such const waits for it. The stored
/// value node stays the initializer, so each read lowers it; one that never
/// types registers last, untyped, and its read reports the initializer's own
/// error.
fn registerValueConsts(self: *Lowering, decls: []const *const Node) void {
    var changed = true;
    while (changed) {
        changed = false;
        registerConstAliases(self, decls);
        for (decls) |decl| {
            const cd = enterValueConst(self, decl) orelse continue;
            const id = self.declId(.{ .const_decl = cd }, decl.source_file);
            if (self.program_index.get(.module_const, id) != null) continue;
            const ty = self.inferExprType(cd.value);
            if (ty == .unresolved) continue;
            self.putModuleConst(id, cd.name, .{ .value = cd.value, .ty = ty });
            changed = true;
        }
    }
    for (decls) |decl| {
        const cd = enterValueConst(self, decl) orelse continue;
        const id = self.declId(.{ .const_decl = cd }, decl.source_file);
        if (self.program_index.get(.module_const, id) == null)
            self.putModuleConst(id, cd.name, .{ .value = cd.value, .ty = .unresolved });
    }
}

/// Enter `decl`'s declaration context and answer its const when it is untyped
/// and its initializer calls a function returning a value, reads a type's
/// value member, or reads a member or element of a value. A namespace prefix
/// types as no value, so a qualified alias stays with the alias passes.
fn enterValueConst(self: *Lowering, decl: *const Node) ?*const ast.ConstDecl {
    if (decl.data != .const_decl) return null;
    const cd = &decl.data.const_decl;
    if (cd.type_annotation != null) return null;
    self.setDeclarationContext(decl);
    switch (cd.value.data) {
        .call => {
            const source = self.current_source_file orelse self.main_file orelse return null;
            return if (valueMayBindType(self, cd.value, source)) null else cd;
        },
        .field_access => |fa| return switch (self.inferExprType(fa.object)) {
            .unresolved => null,
            .type_value => if (self.inferExprType(cd.value) == .type_value) null else cd,
            else => cd,
        },
        .index_expr => |ie| return switch (self.inferExprType(ie.object)) {
            .unresolved, .type_value => null,
            else => cd,
        },
        else => return null,
    }
}

const DeferredDeclKind = enum {
    untyped_struct_const,
    typed_inferred_const,
    array_const,
    typed_inferred_global,
    untyped_inferred_global,
};

const DeferredDecl = struct {
    decl: *const Node,
    kind: DeferredDeclKind,
    done: bool = false,
};

fn isInferredArrayAnnotation(ta: ?*const Node) bool {
    const node = ta orelse return false;
    return node.data == .array_type_expr and node.data.array_type_expr.length == null;
}

fn isInferredArrayValue(val: ?*const Node) bool {
    const node = val orelse return false;
    return switch (node.data) {
        .struct_literal => |sl| isInferredArrayAnnotation(sl.type_expr),
        .array_literal => |al| isInferredArrayAnnotation(al.type_expr),
        else => false,
    };
}

fn inferExprTypeQuiet(self: *Lowering, node: *const Node) TypeId {
    const mute = Lowering.Mute.enter(self);
    defer mute.restore();
    return self.inferExprType(node);
}

fn isTypedModuleConstValue(value: *const Node) bool {
    return switch (value.data) {
        .int_literal, .float_literal, .bool_literal, .string_literal, .char_literal, .undef_literal, .default_value, .null_literal, .enum_literal, .binary_op, .unary_op, .struct_literal, .cast_expr, .identifier, .field_access, .index_expr => true,
        .call => Lowering.layoutQuery(value) != null,
        else => false,
    };
}

fn hasDeferredDecl(items: anytype, decl: *const Node) bool {
    for (items) |entry| if (entry.decl == decl) return true;
    return false;
}

fn finishUnresolvedDeferredDecls(self: *Lowering, deferred: []const DeferredDecl, decls: []const *const Node) void {
    var has_unresolved = false;
    for (deferred) |entry| {
        if (!entry.done) {
            has_unresolved = true;
            break;
        }
    }
    if (!has_unresolved) return;

    const deps = self.alloc.alloc([]usize, deferred.len) catch @panic("out of memory");
    defer {
        for (deps) |list| if (list.len > 0) self.alloc.free(list);
        self.alloc.free(deps);
    }
    @memset(deps, &.{});
    for (deferred, 0..) |entry, i| {
        if (entry.done) continue;
        self.setDeclarationContext(entry.decl);
        deps[i] = collectDeferredDeps(self, entry, deferred, decls);
    }

    const handled = self.alloc.alloc(bool, deferred.len) catch @panic("out of memory");
    defer self.alloc.free(handled);
    @memset(handled, false);

    const failed = self.alloc.alloc(bool, deferred.len) catch @panic("out of memory");
    defer self.alloc.free(failed);
    @memset(failed, false);

    const scratch = self.alloc.alloc(bool, deferred.len) catch @panic("out of memory");
    defer self.alloc.free(scratch);
    const scratch2 = self.alloc.alloc(bool, deferred.len) catch @panic("out of memory");
    defer self.alloc.free(scratch2);
    const in_scc = self.alloc.alloc(bool, deferred.len) catch @panic("out of memory");
    defer self.alloc.free(in_scc);

    for (deferred, 0..) |entry, i| {
        if (entry.done or handled[i]) continue;
        if (!canReach(deps, i, i, scratch)) continue;
        @memset(in_scc, false);
        var pure_alias_scc = true;
        var alias_cycle_reported = false;
        for (deferred, 0..) |other, j| {
            if (other.done or handled[j]) continue;
            if (j != i and !(canReach(deps, i, j, scratch) and canReach(deps, j, i, scratch2))) continue;
            in_scc[j] = true;
            if (!isPureConstAliasDecl(other.decl)) {
                pure_alias_scc = false;
            } else if (self.alias_cycle_diagnosed.contains(@intFromPtr(&other.decl.data.const_decl))) {
                alias_cycle_reported = true;
            }
        }
        if (!(pure_alias_scc and alias_cycle_reported)) {
            self.setDeclarationContext(entry.decl);
            if (self.diagnostics) |d| {
                const info = deferredDeclNameAndSpan(entry.decl);
                d.addFmt(.err, info.value_span, "constant '{s}' depends on itself", .{info.name});
            }
        }
        for (deferred, 0..) |other, j| {
            if (!in_scc[j]) continue;
            self.setDeclarationContext(other.decl);
            poisonDeferredDecl(self, other);
            handled[j] = true;
            failed[j] = true;
        }
    }

    for (deferred, 0..) |entry, i| {
        if (entry.done or handled[i] or deps[i].len != 0) continue;
        self.setDeclarationContext(entry.decl);
        const errors_before = errorCount(self);
        diagnoseDeferredDecl(self, entry);
        handled[i] = true;
        if (errorCount(self) > errors_before) {
            failed[i] = true;
            poisonDeferredDeclIfMissing(self, entry);
        }
    }

    var progress = true;
    while (progress) {
        progress = false;
        for (deferred, 0..) |entry, i| {
            if (entry.done or handled[i]) continue;
            var all_deps_handled = true;
            var any_dep_failed = false;
            for (deps[i]) |dep| {
                if (!handled[dep]) {
                    all_deps_handled = false;
                    break;
                }
                if (failed[dep]) any_dep_failed = true;
            }
            if (!all_deps_handled) continue;
            self.setDeclarationContext(entry.decl);
            if (any_dep_failed) {
                poisonDeferredDecl(self, entry);
                failed[i] = true;
            } else {
                const errors_before = errorCount(self);
                diagnoseDeferredDecl(self, entry);
                if (errorCount(self) > errors_before) {
                    failed[i] = true;
                    poisonDeferredDeclIfMissing(self, entry);
                }
            }
            handled[i] = true;
            progress = true;
        }
    }
}

fn collectDeferredDeps(self: *Lowering, entry: DeferredDecl, deferred: []const DeferredDecl, decls: []const *const Node) []usize {
    var out = std.ArrayList(usize).empty;
    switch (entry.kind) {
        .untyped_struct_const => {
            const sl = &entry.decl.data.const_decl.value.data.struct_literal;
            if (isInferredArrayAnnotation(sl.type_expr) or (sl.struct_name == null and sl.type_expr == null)) {
                collectSpreadDepsFromFieldInits(self, sl.field_inits, deferred, decls, &out);
            }
        },
        .typed_inferred_const => {
            const val = entry.decl.data.const_decl.value;
            collectDeferredDepsFromInit(self, val, true, deferred, decls, &out);
        },
        .array_const => {
            const al = &entry.decl.data.const_decl.value.data.array_literal;
            collectSpreadDepsFromElements(self, al.elements, deferred, decls, &out);
        },
        .typed_inferred_global => {
            if (entry.decl.data.var_decl.value) |val| {
                collectDeferredDepsFromInit(self, val, true, deferred, decls, &out);
            }
        },
        .untyped_inferred_global => {
            collectDeferredDepsFromInit(self, entry.decl.data.var_decl.value.?, false, deferred, decls, &out);
        },
    }
    return out.toOwnedSlice(self.alloc) catch @panic("out of memory");
}

fn collectDeferredDepsFromInit(self: *Lowering, val: *const Node, include_copy: bool, deferred: []const DeferredDecl, decls: []const *const Node, out: *std.ArrayList(usize)) void {
    switch (val.data) {
        .struct_literal => |sl| collectSpreadDepsFromFieldInits(self, sl.field_inits, deferred, decls, out),
        .array_literal => |al| collectSpreadDepsFromElements(self, al.elements, deferred, decls, out),
        .identifier, .field_access => if (include_copy) collectDeferredDepsFromOperand(self, val, deferred, decls, out),
        else => {},
    }
}

fn collectSpreadDepsFromFieldInits(self: *Lowering, inits: []const ast.StructFieldInit, deferred: []const DeferredDecl, decls: []const *const Node, out: *std.ArrayList(usize)) void {
    for (inits) |fi| {
        if (fi.value.data == .spread_expr) {
            collectDeferredDepsFromOperand(self, fi.value.data.spread_expr.operand, deferred, decls, out);
        }
    }
}

fn collectSpreadDepsFromElements(self: *Lowering, elements: []const *const Node, deferred: []const DeferredDecl, decls: []const *const Node, out: *std.ArrayList(usize)) void {
    for (elements) |elem| {
        if (elem.data == .spread_expr) {
            collectDeferredDepsFromOperand(self, elem.data.spread_expr.operand, deferred, decls, out);
        }
    }
}

fn collectDeferredDepsFromOperand(self: *Lowering, operand: *const Node, deferred: []const DeferredDecl, decls: []const *const Node, out: *std.ArrayList(usize)) void {
    switch (operand.data) {
        .identifier, .field_access => {
            const target = resolveDeferredTarget(self, operand, deferred, decls) orelse return;
            for (out.items) |existing| if (existing == target) return;
            out.append(self.alloc, target) catch @panic("out of memory");
        },
        .struct_literal => |sl| collectSpreadDepsFromFieldInits(self, sl.field_inits, deferred, decls, out),
        .array_literal => |al| collectSpreadDepsFromElements(self, al.elements, deferred, decls, out),
        else => {},
    }
}

fn lookupDeferredSingleAuthor(self: *Lowering, operand: *const Node, from: []const u8) ?resolver_mod.RawAuthor {
    return switch (operand.data) {
        .identifier => |id| blk: {
            const env = self.current_environment orelse self.environmentForSource(from) orelse break :blk null;
            var res = self.resolver();
            const set = res.collectVisibleAuthors(id.name, env, .user_bare_flat);
            defer if (set.flat.len > 0) self.alloc.free(set.flat);
            if (set.own) |o| break :blk o;
            if (set.flat.len == 1) break :blk set.flat[0];
            break :blk null;
        },
        .field_access => self.nameAuthor(operand, from),
        else => null,
    };
}

fn resolveDeferredTarget(self: *Lowering, operand: *const Node, deferred: []const DeferredDecl, decls: []const *const Node) ?usize {
    const mute = Lowering.Mute.enter(self);
    defer mute.restore();
    if (self.program_index.decl_table != null) {
        const from = self.current_source_file orelse self.main_file;
        if (from) |src| {
            if (self.current_environment != null or self.environmentForSource(src) != null) {
                var cur = lookupDeferredSingleAuthor(self, operand, src) orelse return null;
                var visited: std.ArrayList(*const ast.ConstDecl) = .empty;
                defer visited.deinit(self.alloc);
                while (true) {
                    if (findUnresolvedDeferredByRaw(deferred, cur.raw)) |idx| return idx;
                    const cd = switch (cur.raw) {
                        .const_decl => |c| switch (c.value.data) {
                            .identifier, .field_access => c,
                            else => return null,
                        },
                        else => return null,
                    };
                    for (visited.items) |seen| if (seen == cd) return null;
                    visited.append(self.alloc, cd) catch @panic("out of memory");
                    const saved = self.lexicalContext();
                    defer self.restoreLexicalContext(saved);
                    self.setAuthorContext(cur.id);
                    cur = lookupDeferredSingleAuthor(self, cd.value, cur.source) orelse return null;
                }
            }
        }
    }
    if (operand.data != .identifier) return null;
    var name = operand.data.identifier.name;
    var visited: std.ArrayList(*const ast.ConstDecl) = .empty;
    defer visited.deinit(self.alloc);
    while (true) {
        if (findUnresolvedDeferredByName(deferred, name)) |idx| return idx;
        const alias_cd = findIdentifierConstDecl(decls, name) orelse return null;
        for (visited.items) |seen| if (seen == alias_cd) return null;
        visited.append(self.alloc, alias_cd) catch @panic("out of memory");
        name = alias_cd.value.data.identifier.name;
    }
}

fn findUnresolvedDeferredByRaw(deferred: []const DeferredDecl, raw: imports.RawDeclRef) ?usize {
    for (deferred, 0..) |entry, i| {
        if (entry.done) continue;
        const matched = switch (raw) {
            .const_decl => |cd| entry.decl.data == .const_decl and &entry.decl.data.const_decl == cd,
            .var_decl => |vd| entry.decl.data == .var_decl and &entry.decl.data.var_decl == vd,
            else => false,
        };
        if (matched) return i;
    }
    return null;
}

fn findUnresolvedDeferredByName(deferred: []const DeferredDecl, name: []const u8) ?usize {
    for (deferred, 0..) |entry, i| {
        if (entry.done) continue;
        const entry_name = switch (entry.decl.data) {
            .const_decl => |cd| cd.name,
            .var_decl => |vd| vd.name,
            else => continue,
        };
        if (std.mem.eql(u8, entry_name, name)) return i;
    }
    return null;
}

fn findIdentifierConstDecl(decls: []const *const Node, name: []const u8) ?*const ast.ConstDecl {
    for (decls) |decl| {
        if (decl.data != .const_decl) continue;
        const cd = &decl.data.const_decl;
        if (std.mem.eql(u8, cd.name, name) and cd.value.data == .identifier) return cd;
    }
    return null;
}

fn canReach(deps: []const []usize, start: usize, target: usize, scratch: []bool) bool {
    @memset(scratch, false);
    return dfsReach(deps, start, target, scratch);
}

fn dfsReach(deps: []const []usize, cur: usize, target: usize, visited: []bool) bool {
    for (deps[cur]) |next| {
        if (next == target) return true;
        if (visited[next]) continue;
        visited[next] = true;
        if (dfsReach(deps, next, target, visited)) return true;
    }
    return false;
}

fn isPureConstAliasDecl(decl: *const Node) bool {
    if (decl.data != .const_decl) return false;
    return switch (decl.data.const_decl.value.data) {
        .identifier, .field_access => true,
        else => false,
    };
}

fn deferredDeclNameAndSpan(decl: *const Node) struct { name: []const u8, value_span: ast.Span } {
    return switch (decl.data) {
        .const_decl => |cd| .{ .name = cd.name, .value_span = cd.value.span },
        .var_decl => |vd| .{ .name = vd.name, .value_span = if (vd.value) |v| v.span else vd.name_span },
        else => unreachable,
    };
}

fn diagnoseDeferredDecl(self: *Lowering, entry: DeferredDecl) void {
    switch (entry.kind) {
        .untyped_struct_const => {
            const cd = &entry.decl.data.const_decl;
            const sl = &cd.value.data.struct_literal;
            if (isInferredArrayAnnotation(sl.type_expr)) {
                _ = self.resolveInferredArrayFromStructLiteral(sl.type_expr.?, sl, true);
                return;
            }
            self.putModuleConst(self.declId(.{ .const_decl = cd }, entry.decl.source_file), cd.name, .{ .value = cd.value, .ty = .unresolved });
            self.registerComptimeTypeListAlias(cd);
            self.maybeRegisterConstStructGlobal(cd);
        },
        .typed_inferred_const => self.registerTypedModuleConst(&entry.decl.data.const_decl),
        .array_const => self.registerConstArrayGlobal(&entry.decl.data.const_decl),
        .typed_inferred_global, .untyped_inferred_global => self.registerTopLevelGlobal(&entry.decl.data.var_decl),
    }
}

fn poisonDeferredDecl(self: *Lowering, entry: DeferredDecl) void {
    switch (entry.decl.data) {
        .const_decl => |*cd| {
            self.putModuleConst(
                self.declId(.{ .const_decl = cd }, entry.decl.source_file),
                cd.name,
                .{ .value = cd.value, .ty = .unresolved, .poisoned = true },
            );
        },
        .var_decl => |*vd| poisonTopLevelGlobal(self, vd),
        else => {},
    }
}

fn poisonDeferredDeclIfMissing(self: *Lowering, entry: DeferredDecl) void {
    switch (entry.decl.data) {
        .const_decl => |*cd| {
            const id = self.declId(.{ .const_decl = cd }, entry.decl.source_file);
            if (self.program_index.get(.module_const, id) == null and self.program_index.get(.global, id) == null) {
                self.putModuleConst(id, cd.name, .{ .value = cd.value, .ty = .unresolved, .poisoned = true });
            }
        },
        .var_decl => |*vd| {
            const existing = self.global_decl_infos.get(vd);
            if (existing == null or existing.?.ty == .unresolved) {
                poisonTopLevelGlobal(self, vd);
            }
        },
        else => {},
    }
}

fn poisonTopLevelGlobal(self: *Lowering, vd: *const ast.VarDecl) void {
    const gid = if (self.global_decl_infos.get(vd)) |registered| blk: {
        self.module.globals.items[registered.id.index()].ty = .unresolved;
        break :blk registered.id;
    } else self.module.addGlobal(.{
        .name = self.module.types.internString(vd.extern_name orelse vd.name),
        .ty = .unresolved,
        .init_val = null,
        .is_const = false,
        .is_extern = vd.is_extern,
    });
    const info = program_index_mod.GlobalInfo{ .id = gid, .ty = .unresolved, .poisoned = true };
    self.global_decl_infos.put(vd, info) catch @panic("out of memory while indexing global declaration identity");
    self.putGlobal(self.declId(.{ .var_decl = vd }, self.current_source_file), vd.name, info);
}

fn resolveConstArrayTypeQuiet(self: *Lowering, cd: *const ast.ConstDecl) TypeId {
    const mute = Lowering.Mute.enter(self);
    defer mute.restore();
    const al = &cd.value.data.array_literal;
    if (cd.type_annotation) |ta| {
        const ty = self.resolveDeclTypeAnnotationQuiet(ta, cd.value);
        if (ty == .unresolved) return .unresolved;
        if (self.expandedElementCount(al.elements, false) == null) return .unresolved;
        return ty;
    }
    return self.arrayLiteralType(al) catch .unresolved;
}

/// Register a typed module-level value constant (`AF_INET :i32: 2`). Run in
/// scanDecls pass 2 (after `resolveForwardIdentifierAliases`) so a forward
/// identifier alias in the annotation (`A :: B; B :: i32; K : A : 42;`)
/// resolves to its target rather than a fabricated empty-struct stub, which
/// would otherwise mistype the constant.
pub fn registerTypedModuleConst(self: *Lowering, cd: *const ast.ConstDecl) void {
    const ta = cd.type_annotation orelse return;
    if (!isTypedModuleConstValue(cd.value)) return;
    const ty = self.resolveDeclTypeAnnotation(ta, cd.value);
    // An unresolvable annotation is already diagnosed by the type resolver;
    // don't pile a bogus type-mismatch on top, and don't leave the pass-0
    // placeholder behind as a usable const.
    if (ty == .unresolved) {
        self.dropModuleConst(self.declId(.{ .const_decl = cd }, self.current_source_file));
        return;
    }
    if (!validateTypedConstInit(self, cd, ty)) return;
    // Reconcile the registration with the resolved annotation (pass 0 stored
    // a literal/expression placeholder type), so the const folds and emits at
    // its declared type — the same `put` the literal path always did.
    const info = program_index_mod.ModuleConstInfo{ .value = cd.value, .ty = ty, .declared_type = ty };
    self.putModuleConst(self.declId(.{ .const_decl = cd }, self.current_source_file), cd.name, info);
}

fn validateTypedConstInit(self: *Lowering, cd: *const ast.ConstDecl, ty: TypeId) bool {
    if (self.typedConstInitFits(cd.value, ty)) return true;
    const float_value = if (self.isIntEx(ty) and isFloat(self.inferExprType(cd.value)))
        program_index_mod.evalConstFloatExpr(cd.value, self)
    else
        null;
    if (float_value) |fv| {
        self.diagNonIntegralNarrow(cd.value.span, fv, ty);
    } else if (self.diagnostics) |d| {
        d.addFmt(.err, cd.value.span, "type mismatch: constant '{s}' is declared '{s}' but its initializer is {s}", .{
            cd.name, self.formatTypeName(ty), self.initializerDescription(cd.value),
        });
    }
    self.dropModuleConst(self.declId(.{ .const_decl = cd }, self.current_source_file));
    return false;
}

/// A literal can take a type that its natural type does not convert to.
/// For example, `P : *void : null` is valid even though `void` does not
/// convert to `*void`.
pub fn typedConstInitFits(self: *Lowering, value: *const Node, dst_ty: TypeId) bool {
    if (isFloat(dst_ty) and self.isAdaptableFloat(value)) return true;
    if (self.untypedString(value) != null) return self.stringLiteralFits(dst_ty);
    // An integer-annotated constant accepts a compile-time integral float
    // (`K : i64 : 4.0`, `F : f64 : 2.5; K : i64 : F + 1.5`); `numericConstValue`
    // checks its range. A non-integral one (`F + 0.25`) falls through to the
    // rejecting checks below.
    if (self.isIntEx(dst_ty)) {
        if (program_index_mod.evalConstFloatExpr(value, self)) |fv| {
            if (program_index_mod.isIntegralFloat(fv)) return true;
        }
    }
    return switch (value.data) {
        // `---` zero-inits at any type; `@default` is judged where the constant lowers.
        .undef_literal, .default_value => true,
        // Integer literal → any integer (incl. custom widths) or float
        // (`WIDTH : f32 : 800`).
        .int_literal => self.isIntEx(dst_ty) or isFloat(dst_ty),
        // Char literal → same as int literal (it's an integer code point).
        .char_literal => self.isIntEx(dst_ty) or isFloat(dst_ty),
        // Float literal → a float type only (the float arm emits `constFloat`).
        .float_literal => isFloat(dst_ty),
        .bool_literal => dst_ty == .bool,
        // `null` → a pointer, an optional or an `any`.
        .null_literal => dst_ty == .any or !dst_ty.isBuiltin() and switch (self.module.types.get(dst_ty)) {
            .pointer, .many_pointer, .optional => true,
            else => false,
        },
        .struct_literal => blk: {
            const saved_target = self.target_type;
            self.target_type = dst_ty;
            defer self.target_type = saved_target;
            break :blk self.constExprInitFits(self.inferExprType(value), dst_ty);
        },
        // Const-EXPRESSION initializer (binary_op / unary_op — the only
        // non-literal kinds the caller admits): validate by the initializer's
        // INFERRED type so coverage is type-based, not a per-node-kind
        // allowlist where an unenumerated kind silently escapes. The integer/float fit mirrors the literal arms above.
        else => self.constExprInitFits(self.inferExprType(value), dst_ty),
    };
}

pub fn constExprInitFits(self: *Lowering, init_ty: TypeId, dst_ty: TypeId) bool {
    // An initializer whose type we couldn't infer is left for the use-site /
    // emission diagnostic rather than rejected here (no over-rejection).
    if (init_ty == .unresolved) return true;
    if (self.isIntEx(init_ty)) return self.isIntEx(dst_ty) or isFloat(dst_ty);
    if (isFloat(init_ty)) return isFloat(dst_ty) and !(init_ty == .f64 and dst_ty == .f32);
    if (init_ty == .bool) return dst_ty == .bool;
    if (init_ty == .string_z) return dst_ty == .string_z or dst_ty == .string;
    if (self.module.types.get(init_ty) == .optional and self.coercionResolver().classify(init_ty, dst_ty) == .optional_wrap) return true;
    return self.module.types.sameType(init_ty, dst_ty);
}

/// What a `@section` holds. One section holds one kind: the linker gives a
/// section one set of flags.
pub const SectionKind = enum {
    code,
    constant,
    variable,

    fn noun(kind: SectionKind) []const u8 {
        return switch (kind) {
            .code => "code",
            .constant => "constant data",
            .variable => "mutable data",
        };
    }
};

pub const SectionClaim = struct {
    kind: SectionKind,
    owner: []const u8,
};

/// What a symbol names: a function's code or a global's data.
pub const SymbolKind = enum {
    code,
    data,

    fn noun(kind: SymbolKind) []const u8 {
        return switch (kind) {
            .code => "function",
            .data => "global",
        };
    }
};

/// The declaration that exports a symbol.
pub const ExportClaim = struct {
    decl: *const anyopaque,
    owner: []const u8,
    kind: SymbolKind,
};

/// The first `@extern` that imports a symbol.
pub const ImportClaim = struct {
    owner: []const u8,
    kind: SymbolKind,
};

/// Whether an import of `imported` can name the symbol that an export of
/// `exported` defines: only a function and an `@extern` function, which
/// `dedupeExternSymbol` binds to it or refuses for its signature.
fn importNamesExport(imported: SymbolKind, exported: SymbolKind) bool {
    return imported == .code and exported == .code;
}

/// Claim the exported `symbol` for `decl`: a diagnostic at `span` when
/// another declaration exports it, when LLVM reserves it, or when an
/// `@extern` imports it.
fn claimExport(self: *Lowering, symbol: []const u8, decl: *const anyopaque, owner: []const u8, kind: SymbolKind, span: ast.Span) void {
    const entry = self.export_claims.getOrPut(self.alloc, symbol) catch @panic("out of memory");
    if (entry.found_existing) {
        if (entry.value_ptr.decl != decl) {
            if (self.diagnostics) |d| d.addFmt(.err, span, "'{s}' exports the symbol '{s}', which '{s}' exports", .{ owner, symbol, entry.value_ptr.owner });
        }
        return;
    }
    entry.value_ptr.* = .{ .decl = decl, .owner = owner, .kind = kind };
    if (std.mem.startsWith(u8, symbol, "llvm.")) {
        if (self.diagnostics) |d| d.addFmt(.err, span, "'{s}' exports the symbol '{s}', and LLVM reserves the symbols that start with 'llvm.'", .{ owner, symbol });
        return;
    }
    const imported = self.import_claims.get(symbol) orelse return;
    if (importNamesExport(imported.kind, kind)) return;
    if (self.diagnostics) |d| d.addFmt(.err, span, "the {s} '{s}' exports the symbol '{s}', which the '@extern' {s} '{s}' imports", .{
        kind.noun(), owner, symbol, imported.kind.noun(), imported.owner,
    });
}

/// Claim the `symbol` that the `@extern` `owner` imports: a diagnostic at
/// `span` when the program exports it.
fn claimImport(self: *Lowering, symbol: []const u8, owner: []const u8, kind: SymbolKind, span: ast.Span) void {
    const entry = self.import_claims.getOrPut(self.alloc, symbol) catch @panic("out of memory");
    if (!entry.found_existing) entry.value_ptr.* = .{ .owner = owner, .kind = kind };
    const exported = self.export_claims.get(symbol) orelse return;
    if (importNamesExport(kind, exported.kind)) return;
    if (self.diagnostics) |d| d.addFmt(.err, span, "the '@extern' {s} '{s}' imports the symbol '{s}', which the {s} '{s}' exports", .{
        kind.noun(), owner, symbol, exported.kind.noun(), exported.owner,
    });
}

/// The section `storage` names, claimed for `kind`: a diagnostic when an
/// earlier declaration put another kind into it.
pub fn claimSection(self: *Lowering, storage: ast.StorageAttrs, kind: SectionKind, owner: []const u8) ?StringId {
    const section = storage.section orelse return null;
    const entry = self.section_claims.getOrPut(self.alloc, section) catch @panic("out of memory");
    if (!entry.found_existing) {
        entry.value_ptr.* = .{ .kind = kind, .owner = owner };
    } else if (entry.value_ptr.kind != kind) {
        if (self.diagnostics) |d| d.addFmt(.err, storage.section_span, "section '{s}' holds the {s} '{s}', so it cannot hold the {s} '{s}'", .{
            section, entry.value_ptr.kind.noun(), entry.value_ptr.owner, kind.noun(), owner,
        });
    }
    return self.module.types.internString(section);
}

/// The alignment `@align(N)` gives storage of type `ty`, or a function's code
/// when `ty` is null: `N` when it is a compile-time power of two of at least
/// the type's alignment, else a diagnostic and null.
pub fn storageAlignment(self: *Lowering, storage: ast.StorageAttrs, ty: ?TypeId) ?u32 {
    const node = storage.alignment orelse return null;
    const n = self.evalComptimeInt(node) orelse {
        if (self.diagnostics) |d| d.addFmt(.err, node.span, "'@align' takes a compile-time integer", .{});
        return null;
    };
    if (n <= 0 or !std.math.isPowerOfTwo(n) or n > std.math.maxInt(u32)) {
        if (self.diagnostics) |d| d.addFmt(.err, node.span, "'@align({d})' is not a power of two from 1 to 2147483648", .{n});
        return null;
    }
    const storage_ty = ty orelse return @intCast(n);
    const natural = self.module.types.typeAlignBytes(storage_ty);
    if (n < natural) {
        if (self.diagnostics) |d| d.addFmt(.err, node.span, "'@align({d})' is below the alignment {d} of type '{s}'", .{ n, natural, self.formatTypeName(storage_ty) });
        return null;
    }
    return @intCast(n);
}

/// The `@align`, `@section` and `@export` of the module-scope binding `decl`
/// onto its global `gid`. An exported global takes its symbol as its name.
fn placeGlobal(self: *Lowering, gid: inst_mod.GlobalId, decl: *const anyopaque, storage: ast.StorageAttrs, kind: SectionKind, name: []const u8, name_span: ast.Span, export_symbol: ?[]const u8) void {
    const global = &self.module.globals.items[gid.index()];
    global.alignment = storageAlignment(self, storage, global.ty);
    global.section = claimSection(self, storage, kind, name);
    if (export_symbol) |symbol| {
        claimExport(self, symbol, decl, name, .data, name_span);
        global.is_export = true;
        global.name = self.module.types.internString(symbol);
    }
    if (storage.section != null) global.site = .{ .file = self.current_source_file, .start = storage.section_span.start, .end = storage.section_span.end };
}

/// The declaration span, `@align` and `@section` of function `fd` onto its
/// function `fid`.
pub fn placeFunction(self: *Lowering, fd: *const ast.FnDecl, fid: FuncId) void {
    if (fd.extern_export == .export_) claimExport(self, fd.extern_name orelse fd.name, fd, fd.name, .code, fd.name_span);
    const alignment = storageAlignment(self, fd.storage, null);
    const section = claimSection(self, fd.storage, .code, fd.name);
    const func = self.module.getFunctionMut(fid);
    const decl = if (fd.name_span.end > 0) fd.name_span else fd.body.span;
    func.decl_span = .{ .start = decl.start, .end = decl.end };
    func.alignment = alignment;
    func.section = section;
    if (fd.storage.section != null) func.site = .{ .file = self.current_source_file, .start = fd.storage.section_span.start, .end = fd.storage.section_span.end };
}

/// The `@align`, `@section` and `@export` of the module-scope constant `cd`
/// onto its immutable global `gid`.
pub fn placeConstGlobal(self: *Lowering, gid: inst_mod.GlobalId, cd: *const ast.ConstDecl) void {
    placeGlobal(self, gid, cd, cd.storage, .constant, cd.name, cd.name_span, exportSymbol(cd.is_export, cd.export_name, cd.name));
}

/// The symbol of an `@export` binding: its `@export("sym")` name or its own.
fn exportSymbol(is_export: bool, export_name: ?[]const u8, name: []const u8) ?[]const u8 {
    if (!is_export) return null;
    return export_name orelse name;
}

/// Whether a constant declares storage: `@export`, `@section` or `@align`.
pub fn constHasStorage(cd: *const ast.ConstDecl) bool {
    return cd.is_export or cd.storage.section != null or cd.storage.alignment != null;
}

fn refuseStorageValue(self: *Lowering, cd: *const ast.ConstDecl) void {
    if (self.diagnostics) |d|
        d.addFmt(.err, cd.value.span, "constant '{s}' declares storage, so its value must be a compile-time constant", .{cd.name});
}

/// Register a typed scalar `::` constant that declares storage
/// (`MAGIC : u32 @export("magic") : 0x5358;`) as an immutable global. Reads
/// load it; folds read the module constant.
fn registerConstScalarGlobal(self: *Lowering, cd: *const ast.ConstDecl) void {
    const src = self.current_source_file orelse self.main_file orelse return;
    const ci = self.sourceModuleConst(src, cd.name) orelse {
        // `lowerComptimeGlobal` places a `@run` constant.
        if (cd.value.data != .comptime_expr) refuseStorageValue(self, cd);
        return;
    };
    if (ci.ty == .unresolved) return;
    const errors_before = errorCount(self);
    const init_val = self.constExprValue(cd.value, ci.ty) orelse {
        if (errorCount(self) == errors_before) refuseStorageValue(self, cd);
        return;
    };
    const gid = self.module.addGlobal(.{
        .name = self.module.types.internString(cd.name),
        .ty = ci.ty,
        .init_val = init_val,
        .is_const = true,
    });
    placeConstGlobal(self, gid, cd);
    self.putGlobal(self.declId(.{ .const_decl = cd }, self.current_source_file), cd.name, .{ .id = gid, .ty = ci.ty });
}

/// Register an array-typed `::` constant (`K : [4]i64 : .[...]`, or the
/// untyped `A :: .[1, 2, 3]`) as an IMMUTABLE module global: one storage,
/// reads GEP it, the emitter marks it LLVMSetGlobalConstant, dead-global
/// elimination drops it when unused. Source-aware reads come for free via
/// `selectGlobalAuthor` (the per-source partition is written here).
pub fn registerConstArrayGlobal(self: *Lowering, cd: *const ast.ConstDecl) void {
    const al = &cd.value.data.array_literal;
    const arr_ty = if (cd.type_annotation) |ta| self.resolveDeclTypeAnnotation(ta, cd.value) else self.builtArrayLiteralType(al, cd.value.span) orelse return;
    if (arr_ty == .unresolved) return; // annotation already diagnosed
    if (arr_ty.isBuiltin() or self.module.types.get(arr_ty) != .array) {
        if (self.diagnostics) |d|
            d.addFmt(.err, cd.value.span, "constant '{s}' has an array-literal initializer but its type is not an array type", .{cd.name});
        return;
    }
    const dim = self.module.types.get(arr_ty).array.length;
    const expanded_len = self.expandedElementCount(al.elements, true) orelse return;
    if (dim != expanded_len) {
        if (self.diagnostics) |d|
            d.addFmt(.err, cd.value.span, "constant '{s}' declares [{d}] elements but its initializer has {d}", .{ cd.name, dim, expanded_len });
        return;
    }
    const errors_before = errorCount(self);
    const evaluated = holdsUnfoldablePart(self, .{ .elements = al.elements }, arr_ty);
    const init_val = if (evaluated) null else self.constArrayLiteral(al.elements, arr_ty);
    if (!evaluated and init_val == null and errorCount(self) == errors_before) {
        if (self.diagnostics) |d|
            d.addFmt(.err, cd.value.span, "constant '{s}' must be initialized by compile-time constant elements", .{cd.name});
        return;
    }
    const name_id = self.module.types.internString(cd.name);
    const gid = self.module.addGlobal(.{
        .name = name_id,
        .ty = arr_ty,
        .init_val = init_val,
        .is_const = true,
    });
    placeConstGlobal(self, gid, cd);
    if (evaluated) self.evaluated_constants.put(self.alloc, cd, gid) catch @panic("out of memory");
    self.putGlobal(self.declId(.{ .const_decl = cd }, self.current_source_file), cd.name, .{ .id = gid, .ty = arr_ty });
    // ALSO register as a module const so the comptime folders see the
    // elements (`K.len` / `K[<const idx>]` in dims and const exprs).
    // Bare value reads still hit the GLOBAL arm first (identifier arm
    // order), so this never double-emits.
    self.putModuleConst(self.declId(.{ .const_decl = cd }, self.current_source_file), cd.name, .{ .value = cd.value, .ty = arr_ty });
}

/// Fold each global whose initializer waited for the default context, which
/// is emitted. Those that wait for a type are typed first, in rounds with the
/// waiting `name := value;` fields: one reads another in any declaration
/// order.
fn initializeContextReaders(self: *Lowering) void {
    self.context_settled = true;
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    const readers = self.context_readers.keys();
    const contexts = self.context_readers.values();
    var typed_any = false;
    var typed = true;
    while (typed) {
        typed = false;
        for (readers, contexts) |vd, context| {
            if (!awaitsType(self, vd)) continue;
            self.restoreLexicalContext(context);
            registerTopLevelGlobal(self, vd);
            typed = typed or !awaitsType(self, vd);
        }
        typed_any = typed_any or typed;
        typed = self.typeWaitingFields() or typed;
    }
    self.settleFieldTypes();
    if (typed_any) for (self.refreshed_constants.items) |decls| refreshExpressionConstTypes(self, decls);
    for (readers, contexts) |vd, context| {
        self.restoreLexicalContext(context);
        initializeTopLevelGlobal(self, vd);
    }
}

/// Whether global `vd` takes its type from an initializer that gives none
/// yet: one that reads a context field not assembled, or a global not typed.
fn awaitsType(self: *Lowering, vd: *const ast.VarDecl) bool {
    return vd.type_annotation == null and typeCarriesUnresolved(&self.module.types, self.global_decl_infos.get(vd).?.ty);
}

/// Migrate a struct-literal constant to an IMMUTABLE GLOBAL when every
/// field serializes (literals, enum tags, nested aggregates, and — via the
/// fold helpers — const expressions over named consts / const-aggregate
/// leaves). One storage, reads GEP it, `@W` becomes addressable. A const
/// with a NON-serializable field (a call, a runtime read) keeps the inline
/// re-lowering path — per-use evaluation is that class's documented
/// contract. The module-const registration stays either way (folds +
/// fallback share it); bare reads hit the GLOBAL arm first when migrated.
pub fn maybeRegisterConstStructGlobal(self: *Lowering, cd: *const ast.ConstDecl) void {
    if (cd.value.data != .struct_literal) return;
    const src = self.current_source_file orelse self.main_file orelse return;
    const ci = self.sourceModuleConst(src, cd.name) orelse return;
    if (ci.ty.isBuiltin() or (self.module.types.get(ci.ty) != .@"struct" and self.module.types.get(ci.ty) != .array)) {
        if (constHasStorage(cd)) refuseStorageValue(self, cd);
        return;
    }
    const errors_before = errorCount(self);
    const frame = lower.ConstFoldFrame{ .name = cd.name, .environment = self.environmentForSource(src), .parent = null };
    const init_val = self.constStructLiteral(&cd.value.data.struct_literal, ci.ty, cd.value.span, &frame, ci.declared_type != null);
    if (init_val == null and errorCount(self) == errors_before) {
        if (constHasStorage(cd)) refuseStorageValue(self, cd);
        return;
    }
    const name_id = self.module.types.internString(cd.name);
    const gid = self.module.addGlobal(.{
        .name = name_id,
        .ty = ci.ty,
        .init_val = init_val,
        .is_const = true,
    });
    placeConstGlobal(self, gid, cd);
    self.putGlobal(self.declId(.{ .const_decl = cd }, self.current_source_file), cd.name, .{ .id = gid, .ty = ci.ty });
}

/// Register a top-level mutable global (e.g., `context : Context = ---;`).
/// Run AFTER `resolveForwardIdentifierAliases` so a forward identifier alias
/// in the type annotation (`A :: B; B :: i32; g : A = 7;`) resolves to its
/// target instead of a fabricated empty-struct stub, which would otherwise
/// give the global a type that mismatches its initializer at LLVM
/// verification. Globals can't be named in a type position, so
/// deferring them past type/alias registration introduces no ordering hazard.
/// A declaration keeps one slot however many scans register it.
pub fn registerTopLevelGlobal(self: *Lowering, vd: *const ast.VarDecl) void {
    // Use self.resolveType so type aliases like `Handle :: u32;` resolve
    // to their target type (not a synthetic empty struct). When the
    // user omitted the annotation, infer from the initializer
    // expression; extern globals with no annotation are diagnosed
    // because their type can't be inferred without an initializer.
    const var_ty: TypeId = if (vd.type_annotation) |ta|
        self.resolveDeclTypeAnnotation(ta, vd.value)
    else if (vd.value) |val| switch (val.data) {
        .comptime_expr => |ce| self.runGlobalType(self.inferExprType(ce.expr)),
        else => self.inferExprType(val),
    } else blk: {
        if (self.diagnostics) |d|
            d.addFmt(.err, null, "top-level var '{s}' has no type annotation and no initializer to infer from", .{vd.name});
        break :blk .void;
    };
    const ty_span: ?ast.Span = if (vd.type_annotation) |ta| ta.span else null;
    _ = self.refuseCursorEscape(var_ty, ty_span, "declare a global of type");
    _ = self.refuseCursorSignature(var_ty, ty_span);
    // Extern globals reference a symbol defined in libSystem etc.
    // (`_NSConcreteStackBlock : *void @extern();` or `… : *void @extern();`). The C
    // symbol name is the optional override (`extern_name`) or the sx name itself.
    const sym_name = vd.extern_name orelse vd.name;
    if (vd.is_extern and std.mem.startsWith(u8, sym_name, "llvm.")) {
        if (self.diagnostics) |d| d.addFmt(.err, vd.name_span, "an '@extern' cannot bind the LLVM symbol '{s}'", .{sym_name});
        return;
    }
    const name_id = self.module.types.internString(sym_name);
    const gid = shared: {
        if (self.global_decl_infos.get(vd)) |registered| {
            self.module.globals.items[registered.id.index()].ty = var_ty;
            break :shared registered.id;
        }
        if (vd.is_extern) {
            claimImport(self, sym_name, vd.name, .data, vd.name_span);
            for (self.module.globals.items, 0..) |global, i| {
                if (!global.is_extern or global.name != name_id) continue;
                if (!self.module.types.sameType(global.ty, var_ty)) {
                    if (self.diagnostics) |d| d.addFmt(.err, ty_span, "extern symbol '{s}' is already bound with a different type", .{sym_name});
                    break;
                }
                break :shared @import("../inst.zig").GlobalId.fromIndex(@intCast(i));
            }
        }
        const fresh = self.module.addGlobal(.{
            .name = name_id,
            .ty = var_ty,
            .init_val = null,
            .is_const = false,
            .is_extern = vd.is_extern,
        });
        placeGlobal(self, fresh, vd, vd.storage, .variable, vd.name, vd.name_span, exportSymbol(vd.is_export, vd.export_name, vd.name));
        break :shared fresh;
    };
    const info = program_index_mod.GlobalInfo{ .id = gid, .ty = var_ty };
    self.global_decl_infos.put(vd, info) catch @panic("out of memory while indexing global declaration identity");
    self.putGlobal(self.declId(.{ .var_decl = vd }, self.current_source_file), vd.name, info);
}

fn initializeTopLevelGlobals(self: *Lowering, decls: []const *const Node) void {
    for (decls) |decl| {
        if (decl.data != .var_decl) continue;
        self.setDeclarationContext(decl);
        initializeTopLevelGlobal(self, &decl.data.var_decl);
    }
}

/// Register and initialize the global `node` declares before its scan's
/// global pass.
pub fn registerGlobalAhead(self: *Lowering, node: *const Node) void {
    const vd = &node.data.var_decl;
    self.settleModuleJuxtapositions(&.{node});
    registerTopLevelGlobal(self, vd);
    initializeTopLevelGlobal(self, vd);
}

fn initializeTopLevelGlobal(self: *Lowering, vd: *const ast.VarDecl) void {
    const gi = switch (self.selectGlobalAuthor(vd.name)) {
        .resolved => |g| g,
        .untracked => self.program_index.lookup(.global, vd.name) orelse return,
        else => return,
    };
    if (gi.poisoned) return;
    if (gi.id.index() >= self.module.globals.items.len) return;
    // The fold needs the type, which the scan does not give.
    if (!self.context_settled and (awaitsType(self, vd) or self.holdsUntypedField(gi.ty))) {
        self.context_readers.put(self.alloc, vd, self.lexicalContext()) catch @panic("out of memory");
        return;
    }
    if (runInitializer(self, vd, gi.ty) != null) return;
    const saved_wait = self.context_wait;
    self.context_wait = null;
    defer self.context_wait = saved_wait;
    if (holdsUnfoldablePart(self, .{ .global = vd }, gi.ty)) {
        self.evaluated_globals.put(self.alloc, vd, {}) catch @panic("out of memory");
        return;
    }
    if (self.context_wait == null) {
        const saved_global = self.global_initializer;
        self.global_initializer = vd;
        defer self.global_initializer = saved_global;
        const before = self.reportMark();
        // Folding can append to `module.globals`, moving its items.
        const init_val = self.globalInitValue(vd, gi.ty);
        const wait = self.context_wait orelse {
            self.module.globals.items[gi.id.index()].init_val = init_val;
            return;
        };
        // A muted part of the fold that waits first holds no mark.
        self.dropReportsSince(if (wait.diagnostics == null) before else wait);
    }
    self.context_readers.put(self.alloc, vd, self.lexicalContext()) catch @panic("out of memory");
}

/// The initializer of a global, or the elements of an array constant.
const Initializer = union(enum) {
    global: *const ast.VarDecl,
    elements: []const *const Node,
};

/// Whether an initializer of a `ty` folds once each part no constant holds
/// stands in as a zero value, and holds one: a default an `impl Default`
/// sets, which runs code, a variant with a payload, or a union literal. Its
/// value is evaluated rather than folded.
fn holdsUnfoldablePart(self: *Lowering, initializer: Initializer, ty: TypeId) bool {
    if (!reachesUnfoldable(self, ty)) return false;
    const mute = Lowering.Mute.enter(self);
    defer mute.restore();
    const saved = self.unfoldable_probe;
    defer self.unfoldable_probe = saved;
    self.unfoldable_probe = .{};
    const folded = switch (initializer) {
        .global => |vd| self.globalInitValue(vd, ty),
        .elements => |elements| self.constArrayLiteral(elements, ty),
    } != null;
    return folded and self.unfoldable_probe.?.reached;
}

/// Whether a value of `ty` can hold a part no constant holds: a type with an
/// `impl Default`, an enum with a payload, or a union, as the type itself, a
/// field, an array element or an optional's payload.
fn reachesUnfoldable(self: *Lowering, ty: TypeId) bool {
    if (self.implementsDefault(ty)) return true;
    if (ty.isBuiltin()) return false;
    return switch (self.module.types.get(ty)) {
        .@"enum" => |e| e.hasPayload(),
        .@"union" => true,
        .array => |a| reachesUnfoldable(self, a.element),
        .optional => |o| reachesUnfoldable(self, o.child),
        .@"struct" => |st| for (st.fields) |f| {
            if (reachesUnfoldable(self, f.ty)) break true;
        } else false,
        else => false,
    };
}

/// The expression a global's run initializer evaluates for the global's
/// value: a `@run` initializer's, or a whole initializer that holds a part no
/// constant holds. An interface handle global, bare or optional, is built
/// from its written initializer, which refuses `@run`; a global of
/// unresolved type has no type to evaluate against.
fn runInitializer(self: *Lowering, vd: *const ast.VarDecl, ty: TypeId) ?*const Node {
    const v = vd.value orelse return null;
    if (self.evaluated_globals.contains(vd)) return v;
    if (v.data != .comptime_expr or ty == .unresolved) return null;
    const handle_ty = if (!ty.isBuiltin() and self.module.types.get(ty) == .optional) self.module.types.get(ty).optional.child else ty;
    if (self.isErasedProtocolType(handle_ty)) return null;
    return v.data.comptime_expr.expr;
}

/// Give a `@run`-initialized global the wrapper emit evaluates for its value;
/// the scan leaves its payload to it.
fn lowerRunGlobal(self: *Lowering, vd: *const ast.VarDecl) void {
    const gi = self.global_decl_infos.get(vd) orelse return;
    const expr = runInitializer(self, vd, gi.ty) orelse return;
    if (gi.ty == .void) {
        if (self.diagnostics) |d| {
            if (vd.type_annotation) |ta| {
                d.addFmt(.err, ta.span, "'{s}' cannot be declared 'void' — a variable holds a value", .{vd.name});
            } else {
                const span = vd.value.?.span;
                const id = d.addFmtId(.err, span, "'{s}' cannot bind 'void' — this expression produces no value", .{vd.name});
                d.addHelpFmt(id, span, null, "call it as a statement instead of binding its result", .{});
            }
        }
        return;
    }
    const func_id = if (self.evaluated_globals.contains(vd)) built: {
        const saved_global = self.global_initializer;
        self.global_initializer = vd;
        defer self.global_initializer = saved_global;
        break :built self.createGlobalBuilder(vd.name, expr, gi.id, gi.ty);
    } else self.createRunInitializer(vd.name, expr, gi.ty);
    initializeBy(self, gi.id, func_id);
}

/// Give an array constant whose elements hold a part no constant holds the
/// builder emit evaluates for its value.
fn lowerEvaluatedConstant(self: *Lowering, cd: *const ast.ConstDecl) void {
    const gid = self.evaluated_constants.get(cd) orelse return;
    const ty = self.module.globals.items[gid.index()].ty;
    initializeBy(self, gid, self.createGlobalBuilder(cd.name, cd.value, gid, ty));
}

/// Make `func_id` the run wrapper emit evaluates for global `gid`'s value.
fn initializeBy(self: *Lowering, gid: inst_mod.GlobalId, func_id: FuncId) void {
    self.module.globals.items[gid.index()].comptime_func = func_id;
    self.module.getFunctionMut(func_id).initializes = gid;
}

/// Serialize a top-level global's initializer into a static `ConstantValue`.
/// An extern global names a symbol defined elsewhere and carries no payload of
/// its own; it resolves at link. An identifier initializer that names a module
/// constant is materialized from the recorded constant
/// (`K : A : 42; g : A = K;` → 42); a global initialized from an identifier
/// that resolves to no usable constant is rejected with a diagnostic rather
/// than silently zero-initialized — a global has no run site for a dynamic
/// initializer.
pub fn globalInitValue(self: *Lowering, vd: *const ast.VarDecl, var_ty: TypeId) ?inst_mod.ConstantValue {
    if (vd.is_extern) return null;
    const v = vd.value.?;
    const saved_static = self.static_initializer;
    self.static_initializer = true;
    defer self.static_initializer = saved_static;
    if (self.literalNodeType(v, var_ty)) |src| {
        if (!self.checkAssignable(src, var_ty, v.span, "initialize", vd.name)) return null;
    }

    if (!var_ty.isBuiltin() and self.module.types.get(var_ty) == .optional) {
        switch (v.data) {
            .null_literal => return self.nullConstant(var_ty),
            .undef_literal => return .zeroinit,
            .default_value => return self.constDefault(var_ty, v.span, null),
            else => {},
        }
        const init_ty = self.inferExprType(v);
        if (init_ty.isBuiltin() or self.module.types.get(init_ty) != .optional) {
            const child = self.module.types.get(var_ty).optional.child;
            return self.someConstant(child, self.globalInitValuePayload(vd, v, child) orelse return null);
        }
    }

    return self.globalInitValuePayload(vd, v, var_ty);
}

/// The address of the function `v` names, as a static constant of function
/// type `ty`. Null when `v` names no declared, non-generic function or `ty` is
/// no function type. A function the module of `v` does not see, a signature
/// other than `ty`, and an extern whose C ABI takes or gives a slice as one
/// pointer are reported.
pub fn constFuncRef(self: *Lowering, v: *const Node, ty: TypeId) ?inst_mod.ConstantValue {
    if (v.data != .identifier or ty.isBuiltin() or self.module.types.get(ty) != .function) return null;
    const name = v.data.identifier.name;
    if (self.scope) |scope| if (scope.lookup(name) != null) return null;
    const env = self.environmentForSource(self.current_source_file) orelse return null;
    const selected = self.selectCallableAuthor(name, env, .non_generic);
    const fd: *const ast.FnDecl = switch (selected) {
        .func => |sf| sf.decl,
        .none => winner: {
            const winner = self.program_index.lookup(.function, name) orelse return null;
            if (!self.isNameVisible(name)) {
                self.reportHiddenFunction(name, v.span);
                return null;
            }
            break :winner winner;
        },
        else => return null,
    };
    if (fd.type_params.len > 0 or fd.body.data == .intrinsic_expr or fd.llvm_intrinsic != null) return null;
    const fid = self.declFuncId(fd) orelse fid: {
        // An author the scan did not declare, such as one whose name an
        // earlier import also declares, is declared by the fold that reports:
        // a muted fold can run before the types of its signature are
        // registered.
        if (self.diagnostics == null) return null;
        const saved = self.lexicalContext();
        defer self.restoreLexicalContext(saved);
        self.setFunctionContext(fd);
        self.declareFunction(fd, fd.name);
        break :fid self.declFuncId(fd) orelse return null;
    };
    if (self.module.getFunction(fid).ret == .unresolved) {
        // A muted fold runs before the scan registers what an inferred return
        // reads, and the fold that reports settles it.
        if (self.diagnostics == null) return null;
        const saved = self.lexicalContext();
        defer self.restoreLexicalContext(saved);
        self.setFunctionContext(fd);
        self.module.getFunctionMut(fid).ret = self.resolveReturnType(fd);
    }
    const sig = self.functionSignatureType(fid) orelse return null;
    if (!self.module.types.sameType(sig, ty)) {
        if (self.diagnostics) |d|
            d.addFmt(.err, v.span, "'{s}' is a '{s}', and this value must be a '{s}'", .{ name, self.formatTypeName(sig), self.formatTypeName(ty) });
        return null;
    }
    if (fd.extern_export == .extern_ and self.refuseSliceCollapsingValue(fid, name, v.span)) return null;
    self.static_fn_refs.append(self.alloc, .{ .fd = fd, .fid = fid, .name = name, .shadow = selected == .func }) catch @panic("out of memory");
    return .{ .func_ref = fid };
}

/// Lower the body of each function a static initializer names. The name-keyed
/// author lowers through the lazy path, and a shadowed author into its own
/// function.
pub fn lowerStaticFnRefs(self: *Lowering) void {
    var i: usize = 0;
    while (i < self.static_fn_refs.items.len) : (i += 1) {
        const ref = self.static_fn_refs.items[i];
        if (!ref.shadow) {
            self.lazyLowerFunction(ref.name);
        } else if (!self.lowered_fids.contains(ref.fid)) {
            self.lowered_fids.put(ref.fid, {}) catch @panic("out of memory");
            self.lowerFunctionBodyInto(ref.fd, ref.fid, ref.name);
        }
    }
}

/// Serialize a global initializer expression against `var_ty` into a static
/// `ConstantValue`, WITHOUT any optional wrapping (see `globalInitValue`,
/// which handles the optional `{payload, has_value}` layout before calling
/// here). This is the raw payload serializer.
pub fn globalInitValuePayload(self: *Lowering, vd: *const ast.VarDecl, v: *const Node, var_ty: TypeId) ?inst_mod.ConstantValue {
    const errors_before = errorCount(self);
    if (self.readsContext(v)) return self.constExprValue(v, var_ty) orelse self.diagnoseNonConstGlobal(vd, v, errors_before);
    // A borrow-kind protocol-typed global has exactly one static form — the
    // identity erasure of a named global — so its arm runs before the shape
    // dispatch below, which would otherwise serialize an rvalue initializer
    // field-wise against the handle's layout.
    switch (v.data) {
        .undef_literal, .null_literal, .default_value => {},
        else => switch (self.protocolGlobalInit(vd, v, var_ty)) {
            .not_applicable => {},
            .folded => |cv| return cv,
            .refused => return null,
        },
    }
    if (var_ty == .any) switch (v.data) {
        .undef_literal, .null_literal, .default_value => {},
        else => return anyGlobalInit(self, vd, v),
    };
    if (isFloat(var_ty) and self.isAdaptableFloat(v)) return self.constExprValue(v, var_ty);
    if (self.untypedString(v)) |lit| return self.constStringLiteral(lit, var_ty, v.span);
    if (program_index_mod.untypedInteger(v, self) != null)
        return self.constExprValue(v, var_ty) orelse self.diagnoseNonConstGlobal(vd, v, errors_before);
    return switch (v.data) {
        .undef_literal => .zeroinit,
        .default_value => self.constDefault(var_ty, v.span, null) orelse self.diagnoseNonConstGlobal(vd, v, errors_before),
        .null_literal => if (var_ty == .any) self.nullAnyConstant() else if (!var_ty.isBuiltin() and self.module.types.get(var_ty) == .optional) self.nullConstant(var_ty) else .null_val,
        .float_literal => self.constExprValue(v, var_ty),
        .unary_op => blk: {
            const u = v.data.unary_op;
            // `xx <global>` at a protocol-typed global folds to the protocol
            // constant (identity erasure of the global's stable storage).
            // Non-protocol `xx` falls through to the ordinary const-expr fold
            // below.
            if (u.op == .xx) {
                if (self.protocolErasureConst(u.operand, var_ty)) |cv| break :blk cv;
            }
            if (u.op == .address_of and u.operand.data == .identifier) {
                const target_name = u.operand.data.identifier.name;
                switch (self.selectGlobalAuthor(target_name)) {
                    .resolved => |g| break :blk inst_mod.ConstantValue{ .global_ref = g.id },
                    .untracked => if (self.program_index.lookup(.global, target_name)) |g|
                        break :blk inst_mod.ConstantValue{ .global_ref = g.id },
                    else => {},
                }
            }
            break :blk self.constExprValue(v, var_ty) orelse self.diagnoseNonConstGlobal(vd, v, errors_before);
        },
        .bool_literal => |bl| .{ .boolean = bl.value },
        .array_literal => |al| self.constArrayLiteral(al.elements, var_ty) orelse self.diagnoseNonConstGlobal(vd, v, errors_before),
        .struct_literal => |sl| if (self.buildsUnfoldable(&sl, var_ty))
            self.constUnfoldableLiteral(&sl, var_ty, v.span, null) orelse self.diagnoseNonConstGlobal(vd, v, errors_before)
        else if (sl.field_inits.len == 0 and var_ty != .unresolved and self.refuseEmptyLiteral(var_ty, v.span))
            null
        else
            self.constStructLiteral(&sl, var_ty, v.span, null, vd.type_annotation != null) orelse self.diagnoseNonConstGlobal(vd, v, errors_before),
        .identifier => |id| blk: {
            // A bare identifier at a PROTOCOL-typed global is an
            // identity erasure of the named global — the declared type states
            // the conversion, no `xx` needed. Same fold as the explicit
            // `xx <global>` in the unary arm.
            if (self.protocolErasureConst(v, var_ty)) |cv| break :blk cv;
            // A global initialized from a module constant copies the
            // constant's recorded value (typed module consts land in
            // `module_const_map` via `registerTypedModuleConst`, run in the
            // same pass-2 before this). Copy the SOURCE-AWARE author's
            // value (own-wins), folding its RHS in the author's context, and
            // reject a ≥2-flat ambiguity loudly. An own author that is no
            // usable const hides every imported const of the name.
            read: {
                if (!self.program_index.contains(.module_const, id.name)) break :read;
                switch (self.selectModuleConst(id.name)) {
                    .resolved, .none => {},
                    .own_opaque, .not_a_const => break :read,
                    .ambiguous => {
                        if (self.diagnostics) |d|
                            d.addFmt(.err, v.span, "'{s}' is ambiguous: it is declared in multiple flat-imported modules; qualify the reference or remove the duplicate import", .{id.name});
                        break :blk null;
                    },
                }
                if (self.constExprValue(v, var_ty)) |cv| break :blk cv;
            }
            if (errorCount(self) != errors_before) break :blk null;
            if (self.constFuncRef(v, var_ty)) |cv| break :blk cv;
            if (errorCount(self) != errors_before) break :blk null;
            if (self.diagnostics) |d|
                d.addFmt(.err, v.span, "global '{s}' must be initialized by a compile-time constant; '{s}' is not a usable constant here", .{ vd.name, id.name });
            break :blk null;
        },
        // An enum-literal global (`chosen : Color = .green;`, or
        // `Color.green`) serializes to the variant's tag value against the
        // destination enum type.
        .enum_literal => |el| self.constEnumLiteral(&el, var_ty, v.span),
        .field_access => if (self.qualifiedVariantEnum(v)) |ty|
            self.constQualifiedVariant(v, ty, var_ty) orelse self.diagnoseNonConstGlobal(vd, v, errors_before)
        else
            self.diagnoseNonConstGlobal(vd, v, errors_before),
        .call, .cast_expr => self.constExprValue(v, var_ty) orelse self.diagnoseNonConstGlobal(vd, v, errors_before),
        // Any other initializer shape (an arithmetic expression, …) is not a
        // static constant the compiler can evaluate here. Diagnose loudly rather than emit a null payload that
        // silently zero-initializes the global.
        else => blk: {
            if (self.diagnostics) |d|
                d.addFmt(.err, v.span, "global '{s}' must be initialized by a compile-time constant", .{vd.name});
            break :blk null;
        },
    };
}

/// An `any` global is the view `{ payload address, type tag }` `box_any`
/// builds, over a payload global synthesized beside it.
fn anyGlobalInit(self: *Lowering, vd: *const ast.VarDecl, v: *const Node) ?inst_mod.ConstantValue {
    const src_ty = self.inferExprType(v);
    if (src_ty == .unresolved or src_ty == .any) return self.diagnoseNonConstGlobal(vd, v, errorCount(self));
    const payload = self.globalInitValuePayload(vd, v, src_ty) orelse return null;
    const name = std.fmt.allocPrint(self.alloc, "{s}.any", .{vd.name}) catch @panic("out of memory");
    const gid = self.module.addGlobal(.{
        .name = self.module.types.internString(name),
        .ty = src_ty,
        .init_val = payload,
    });
    const fields = self.alloc.alloc(inst_mod.ConstantValue, 2) catch @panic("out of memory");
    fields[0] = .{ .global_ref = gid };
    fields[1] = .{ .int = @intCast(src_ty.index()) };
    return .{ .aggregate = fields };
}

/// A global aggregate initializer (array/struct literal) that does not fully
/// reduce to a compile-time constant is rejected loudly. Without this the
/// `null` payload would fall through to a zero-initialized global, silently
/// dropping the declared fields. An error reported since `errors_before` already
/// names why the initializer did not reduce.
pub fn diagnoseNonConstGlobal(self: *Lowering, vd: *const ast.VarDecl, v: *const Node, errors_before: usize) ?inst_mod.ConstantValue {
    if (errorCount(self) != errors_before) return null;
    if (self.diagnostics) |d|
        d.addFmt(.err, v.span, "global '{s}' must be initialized by a compile-time constant", .{vd.name});
    return null;
}

fn errorCount(self: *Lowering) usize {
    return if (self.diagnostics) |d| d.errorCount() else 0;
}

fn reserveStructLayouts(self: *Lowering, authored: []const *const Node) void {
    const decls = ast.scopeDeclarations(self.alloc, authored) catch @panic("out of memory");
    defer self.alloc.free(decls);
    const saved_source = self.lexicalContext();
    defer self.restoreLexicalContext(saved_source);
    for (decls) |decl| {
        if (decl.data == .namespace_decl) {
            const list = decl.data.namespace_decl.decls;
            if (self.layout_reserved_namespaces.enter(list)) reserveStructLayouts(self, list);
            continue;
        }
        if (decl.data == .runtime_class_decl) {
            if ((self.layout_reserved_decls.getOrPut(decl) catch @panic("out of memory")).found_existing) continue;
            self.setDeclarationContext(decl);
            _ = self.reserveRuntimeClassType(&decl.data.runtime_class_decl);
            continue;
        }
        const td = topLevelTypeDecl(decl) orelse continue;
        if (td != .@"struct" or td.isGeneric()) continue;
        if ((self.layout_reserved_decls.getOrPut(decl) catch @panic("out of memory")).found_existing) continue;
        self.setDeclarationContext(decl);
        _ = self.reserveStructLayout(td.@"struct", decl.source_file);
    }
}

/// Reserve the TypeId of every error set the program declares, a namespaced
/// module's own sets included — a channel that names a set before it interns
/// keeps a member-less placeholder. Each level's own declarations reserve
/// before the namespaces it carries, so a same-name namespaced set never takes
/// a nearer author's slot.
fn reserveErrorSetSlots(self: *Lowering, authored: []const *const Node) void {
    const decls = ast.scopeDeclarations(self.alloc, authored) catch @panic("out of memory");
    defer self.alloc.free(decls);
    for (decls) |decl| {
        const esd = switch (topLevelTypeDecl(decl) orelse continue) {
            .@"error" => |e| e,
            else => continue,
        };
        if ((self.error_set_reserved_decls.getOrPut(decl) catch @panic("out of memory")).found_existing) continue;
        self.setDeclarationContext(decl);
        self.reserveShadowErrorSetSlot(esd);
    }
    for (decls) |decl| {
        if (decl.data != .namespace_decl) continue;
        const list = decl.data.namespace_decl.decls;
        if (self.error_set_reserved_namespaces.enter(list)) reserveErrorSetSlots(self, list);
    }
}

/// Bind each `Name :: A | B` error composition to the interned member set of
/// its operands. Rounds repeat while one binds, so a composition may name
/// another composition.
fn resolveErrorCompositionAliases(self: *Lowering, decls: []const *const Node) void {
    var progressed = true;
    while (progressed) {
        progressed = false;
        for (decls) |decl| {
            if (decl.data != .const_decl) continue;
            const cd = decl.data.const_decl;
            const src = decl.source_file orelse self.main_file orelse continue;
            if (cd.value.data != .binary_op or !mayBeErrorSet(self, cd.value, src)) continue;
            if (aliasResolved(self, &decl.data.const_decl)) continue;
            self.setDeclarationContext(decl);
            const channel = self.composedChannel(cd.value, cd.name) orelse continue;
            self.putTypeAlias(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, channel);
            progressed = true;
        }
    }
}

/// Resolve identifier-RHS type aliases whose target is declared LATER in the
/// file. The forward scan above only registers an alias (`A :: B`) when `B`
/// is already resolved as a type author; a forward target isn't yet present,
/// so `A` is left unregistered and its uses get falsely flagged as an unknown
/// type. Re-resolve to a fixpoint now that every top-level name
/// has been seen, so `A :: B; B :: i32;` converges the same as the ordered
/// `B :: i32; A :: B;`. A value const is never an `.identifier` node
/// (`NotAType :: 123` is an int literal), and an alias whose target is a value
/// const stays unresolved, so neither this pass nor the unknown-type suppression can register a
/// non-type name.
///
/// SOURCE-AWARE. The target `B` is resolved AS SEEN FROM `A`'s
/// OWN source via the source-aware nominal leaf (`selectNominalLeaf` over
/// `type_aliases_by_source` / `moduleTypeAuthor`), NEVER the global
/// `type_alias_map` / global `findByName`. The "already resolved" guard is
/// likewise per-source. When a same-name `B` is authored by a *different*
/// source (e.g. a namespaced import polluting the global alias map last-wins),
/// a global fixpoint would bind `A` to the wrong `B`, re-opening the same-name
/// collision one layer down; resolving against `A`'s source binds
/// the local `B`. The `.pending` outcome (B is itself a not-yet-resolved
/// forward alias) routes BACK into this fixpoint — `A` is skipped this round
/// and converges on a later iteration. `.undeclared` (no type author) and
/// `.not_visible` (a namespaced-only type, not bare-aliasable) leave `A`
/// unwritten; its uses surface the stub / diagnostic, never a silent global
/// leak. The write stays on the unified `putTypeAlias` helper (no-drift
/// invariant — only the helper touches the maps).
pub fn resolveForwardIdentifierAliases(self: *Lowering, decls: []const *const Node) void {
    var progressed = true;
    while (progressed) {
        progressed = false;
        for (decls) |decl| {
            const cd = switch (decl.data) {
                .const_decl => |c| c,
                else => continue,
            };
            const src = decl.source_file orelse self.main_file orelse continue;
            if (aliasResolved(self, &decl.data.const_decl)) continue;
            // A diagnostic the RHS walk raises (an alias cycle) belongs to this
            // declaration's file.
            self.setDeclarationContext(decl);
            // The (leaf-name, from-source, raw) triple to resolve the alias RHS:
            //  • `A :: B`        — a bare identifier; resolve `B` from `src`.
            //  • `A :: ns.Leaf`  — a qualified RHS (`Color :: inner.Color`); the
            //    namespace `ns` binds in the ALIAS author's file (`src`), so pin
            //    `ns` to its target module and resolve `Leaf` THERE. Without this
            //    a re-exported ENUM/union/error alias stays `.pending` and adopts
            //    the empty-struct `{}` stub — which silently name-reconciles for a
            //    struct target but corrupts a non-struct target.
            var qualified_path: ?[]const u8 = null;
            defer if (qualified_path) |path| self.alloc.free(path);
            const target_env, const leaf, const leaf_raw = switch (cd.value.data) {
                .identifier => |rhs| .{ self.current_environment.?, rhs.name, rhs.is_raw },
                .field_access => |fa| blk: {
                    const path = self.qualifiedTypeName(cd.value) orelse continue;
                    // `sel.member` is a slice into `path`; retain that owned
                    // spelling through the `selectNominalLeaf` call below.
                    // Freeing it inside this switch arm leaves `leaf`
                    // dangling and Zig's debug allocator catches the aliased
                    // memcpy while interning the poisoned slice.
                    qualified_path = path;
                    const sel = switch (self.qualifiedMemberVerdictFrom(path, src)) {
                        .selected => |s| s,
                        .not_qualified, .missing, .ambiguous => continue,
                    };
                    break :blk .{ self.program_index.declaration(sel.author.id).environment.?, sel.member, fa.field_is_raw };
                },
                else => continue,
            };
            switch (self.selectNominalLeaf(leaf, target_env, leaf_raw)) {
                .resolved => |tid| {
                    self.putTypeAlias(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, tid);
                    progressed = true;
                },
                // B not yet a resolved type author from this source: a forward
                // alias still pending (re-tried next round), a forward / not-
                // yet-registered named author, an undeclared name, a
                // namespaced-only type that is not bare-aliasable, or an
                // ambiguous same-name shadow (≥2 flat authors). Leave A
                // unwritten — no global last-wins leak; the ambiguity surfaces
                // where A is used.
                .pending, .forward, .undeclared, .not_visible, .private_elsewhere, .not_a_type, .ambiguous => {},
            }
        }
    }
}

/// TRUE when a const-decl RHS is a COMPOSITE type-expression alias whose
/// element/pointee/param/return positions carry name leaves that must defer
/// past the forward-alias fixpoint (tuple, array, slice, optional, pointer,
/// many-pointer, function and closure RHS alike). Bare-name aliases (`.type_expr` / `.identifier`, e.g.
/// `MyFloat :: f64`, `B :: A`) are DELIBERATELY excluded — those resolve
/// through the source-aware `resolveForwardIdentifierAliases` fixpoint.
fn isCompositeAliasRhs(kind: std.meta.Tag(ast.Node.Data)) bool {
    return switch (kind) {
        .tuple_type_expr,
        .array_type_expr,
        .slice_type_expr,
        .optional_type_expr,
        .pointer_type_expr,
        .many_pointer_type_expr,
        .function_type_expr,
        .closure_type_expr,
        => true,
        else => false,
    };
}

/// The `const_decl` behind a composite-type-alias declaration
/// (`NT :: Tuple(...)`, `Bad :: [3]T`, `S :: []T`, `O :: ?T`, `P :: *T`,
/// `F :: (T) -> U`, `CB :: Closure(T) -> U`), or null for any other decl
/// shape.
fn compositeAliasConstDecl(decl: *const Node) ?*const ast.ConstDecl {
    if (decl.data != .const_decl) return null;
    const cd = &decl.data.const_decl;
    if (!isCompositeAliasRhs(cd.value.data) and !addrOfAliasRhs(cd.value)) return null;
    return cd;
}

/// `P :: *T` — the value grammar parses the RHS as address_of, so a
/// pointer-type alias arrives as a unary chain. It is an alias candidate
/// when the chain bottoms out in a name or a composite type shape; the
/// fixpoint resolves or diagnoses it like any other composite alias.
/// (A module `::` const can NOT be a pointer to a value — there is no
/// comptime address — so the type reading is the only valid one.)
fn addrOfAliasRhs(node: *const Node) bool {
    if (node.data != .unary_op) return false;
    const uop = node.data.unary_op;
    if (uop.op != .address_of) return false;
    return switch (uop.operand.data) {
        .identifier, .type_expr, .field_access => true,
        .unary_op => addrOfAliasRhs(uop.operand),
        else => isCompositeAliasRhs(uop.operand.data),
    };
}

/// Registration-time READINESS probe for a tuple-alias RHS: TRUE
/// when every bare type-name leaf in `node` already resolves from `source` —
/// probed via the NON-MINTING `selectNominalLeaf`, so a not-yet-registered
/// element name never gets a permanent empty-struct stub interned under it
/// (the stub is adopted only by NOMINAL decls, never by a later alias, so it
/// would corrupt the layout silently). FALSE defers the alias to
/// the `resolveCompositeAliases` fixpoint (element declared later) or its final
/// rounds (spread / undeclared / builtin-constructor heads — resolved or
/// diagnosed there). Conservative by construction: node kinds without bare
/// name leaves are treated as ready and validated by the post-resolution
/// `typeCarriesUnresolved` check instead.
pub fn typeNodeLeavesReady(self: *Lowering, node: *const Node, source: ?[]const u8) bool {
    const src = source orelse self.main_file orelse return true;
    switch (node.data) {
        // A `..pack` spread can never resolve at a top-level alias (no pack
        // binding exists) — never ready; `registerCompositeAlias` emits the
        // precise message in the final round.
        .spread_expr => return false,
        // Prefix `*` (parsed address_of) in a type position: probe the
        // pointee in behind-ptr mode, same as pointer_type_expr.
        .unary_op => |uop| {
            if (uop.op != .address_of) return true;
            return typeNodeLeavesReadyBehindPtr(self, uop.operand, source);
        },
        .type_expr => |te| return bareTypeLeafReady(self, te.name, src, te.is_raw),
        .identifier => |id| return bareTypeLeafReady(self, id.name, src, id.is_raw),
        // A pointer / many-pointer POINTEE tolerates a forward NOMINAL leaf:
        // `*RouteCtx` behind a function alias declared above `RouteCtx :: struct`
        // is a well-formed pointer regardless of pointee completeness, and the
        // minted forward stub is ADOPTED when the nominal registers (key-stable
        // update) — exactly the working `next: *Node` forward-field pattern the
        // stdlib relies on. So the pointee is probed in
        // `behind_ptr` mode: a bare `.forward` (forward nominal) leaf counts as
        // ready there, while `.pending` (a forward IDENTIFIER ALIAS — never
        // adopted) still defers.
        .pointer_type_expr => |p| return typeNodeLeavesReadyBehindPtr(self, p.pointee_type, source),
        .many_pointer_type_expr => |m| return typeNodeLeavesReadyBehindPtr(self, m.element_type, source),
        .slice_type_expr => |s| return typeNodeLeavesReady(self, s.element_type, source),
        .optional_type_expr => |o| return typeNodeLeavesReady(self, o.inner_type, source),
        // Dimension consts are pre-registered (scan pass 0); only the element
        // carries name leaves. An unresolvable dimension is caught by the
        // post-resolution validation.
        .array_type_expr => |a| return typeNodeLeavesReady(self, a.element_type, source),
        .tuple_type_expr => |tt| {
            for (tt.field_types) |ft| if (!typeNodeLeavesReady(self, ft, source)) return false;
            return true;
        },
        .return_type_expr => |rt| {
            for (rt.field_types) |ft| if (!typeNodeLeavesReady(self, ft, source)) return false;
            return true;
        },
        .closure_type_expr => |ct| {
            // Pack-shaped `Closure(..p)`: no pack binding at an alias — the
            // final round diagnoses it via the resolver's own guards.
            if (ct.pack_name != null) return false;
            for (ct.param_types) |pt| if (!typeNodeLeavesReady(self, pt, source)) return false;
            if (ct.return_type) |r| return typeNodeLeavesReady(self, r, source);
            return true;
        },
        .function_type_expr => |ft| {
            for (ft.param_types) |pt| if (!typeNodeLeavesReady(self, pt, source)) return false;
            if (ft.return_type) |r| return typeNodeLeavesReady(self, r, source);
            return true;
        },
        // Generic instantiation element (`List(i64)`): the head's template
        // must be registered; a qualified head resolves through the stateful
        // resolver's namespace guards, and the builtin `@Vector` constructor
        // head has no template — both land in the last-chance round. A
        // VALUE-const arg (`@Vector(N, f32)`) is a name that never enters the
        // alias table, so it probes not-ready and likewise settles in the
        // last-chance round.
        .parameterized_type_expr => |pt| {
            const qualified = std.mem.indexOfScalar(u8, pt.name, '.') != null;
            const base = if (std.mem.lastIndexOfScalar(u8, pt.name, '.')) |dot| pt.name[dot + 1 ..] else pt.name;
            const head_ready = qualified or self.program_index.contains(.struct_template, base);
            if (!head_ready) return false;
            for (pt.args) |arg| if (!typeNodeLeavesReady(self, arg, source)) return false;
            return true;
        },
        // Literals (array dims / `@Vector` lanes), inline type decls, error
        // types, … — no bare name leaf to probe; owned by the stateful
        // resolver + post-validation.
        else => return true,
    }
}

/// Readiness probe for a POINTER/MANY-POINTER pointee. Same as
/// `typeNodeLeavesReady` except a bare NOMINAL leaf that is declared-but-not-
/// yet-registered (`.forward`) counts as READY: a pointer to a forward nominal
/// is a well-formed pointer TypeId, and the minted forward stub is adopted
/// (key-stable) when the nominal registers. A nested pointer keeps `behind_ptr`
/// mode; any non-pointer composite inside reverts to the strict value-position
/// probe (`typeNodeLeavesReady`), since an array element / tuple field / slice
/// element behind the pointer is a real value position that must not stub.
fn typeNodeLeavesReadyBehindPtr(self: *Lowering, node: *const Node, source: ?[]const u8) bool {
    const src = source orelse self.main_file orelse return true;
    return switch (node.data) {
        .type_expr => |te| bareTypeLeafReadyBehindPtr(self, te.name, src, te.is_raw),
        .identifier => |id| bareTypeLeafReadyBehindPtr(self, id.name, src, id.is_raw),
        .pointer_type_expr => |p| typeNodeLeavesReadyBehindPtr(self, p.pointee_type, source),
        .many_pointer_type_expr => |m| typeNodeLeavesReadyBehindPtr(self, m.element_type, source),
        // An optional pointee (`*?T`) is a real value payload — strict probe.
        // Every other shape (array/slice/tuple/function/closure/generic) is a
        // value position or owns its own readiness rule; defer to the strict
        // probe so nothing that must not stub slips through behind the pointer.
        else => typeNodeLeavesReady(self, node, source),
    };
}

/// `bareTypeLeafReady`, but a `.forward` (forward NOMINAL) leaf counts as ready
/// — used only behind a pointer, where a forward nominal is a legal pointee
/// (the stub is adopted on registration). `.pending` (forward IDENTIFIER ALIAS,
/// never adopted) still defers.
fn bareTypeLeafReadyBehindPtr(self: *Lowering, name: []const u8, src: []const u8, raw: bool) bool {
    if (std.mem.indexOfScalar(u8, name, '.') != null) return true;
    return switch (self.selectNominalLeaf(name, self.environmentForSource(src).?, raw)) {
        .resolved, .forward => true,
        .pending, .undeclared, .not_visible, .private_elsewhere, .not_a_type, .ambiguous => false,
    };
}

/// TRUE when the bare type name `name` resolves from `src` RIGHT NOW —
/// builtin, registered named type, or already-registered alias — via the
/// non-minting `selectNominalLeaf`. `.pending` / `.forward` (declared but not
/// yet registered) and the terminal failures (undeclared / not-visible /
/// ambiguous) are all "not ready": the fixpoint re-probes the former; the
/// last-chance round surfaces the latter through the stateful resolver's own
/// diagnostics.
fn bareTypeLeafReady(self: *Lowering, name: []const u8, src: []const u8, raw: bool) bool {
    // Qualified names (`ns.T`) resolve through the namespace-edge machinery
    // with its own guards — trust the stateful resolver.
    if (std.mem.indexOfScalar(u8, name, '.') != null) return true;
    return switch (self.selectNominalLeaf(name, self.environmentForSource(src).?, raw)) {
        .resolved => true,
        .pending, .forward, .undeclared, .not_visible, .private_elsewhere, .not_a_type, .ambiguous => false,
    };
}

/// TRUE when any bare type-name leaf in a composite-alias RHS names a
/// still-unregistered composite alias (`pending`) — the reference-cycle probe
/// for `resolveCompositeAliases`' last-chance round. Resolving such an RHS
/// would mint an empty-struct stub for the pending peer that
/// `typeCarriesUnresolved` cannot tell from a real empty struct, silently
/// registering a lying layout.
fn compositeRhsReferencesPending(self: *Lowering, node: *const Node, pending: *const std.AutoHashMap(imports.DeclId, void)) bool {
    switch (node.data) {
        .type_expr => |te| return pendingTypeAlias(self, te.name, pending),
        .identifier => |id| return pendingTypeAlias(self, id.name, pending),
        .pointer_type_expr => |p| return compositeRhsReferencesPending(self, p.pointee_type, pending),
        .many_pointer_type_expr => |m| return compositeRhsReferencesPending(self, m.element_type, pending),
        .slice_type_expr => |s| return compositeRhsReferencesPending(self, s.element_type, pending),
        .optional_type_expr => |o| return compositeRhsReferencesPending(self, o.inner_type, pending),
        .array_type_expr => |a| return compositeRhsReferencesPending(self, a.element_type, pending),
        .tuple_type_expr => |tt| {
            for (tt.field_types) |ft| if (compositeRhsReferencesPending(self, ft, pending)) return true;
            return false;
        },
        .return_type_expr => |rt| {
            for (rt.field_types) |ft| if (compositeRhsReferencesPending(self, ft, pending)) return true;
            return false;
        },
        .closure_type_expr => |ct| {
            for (ct.param_types) |pt| if (compositeRhsReferencesPending(self, pt, pending)) return true;
            if (ct.return_type) |r| return compositeRhsReferencesPending(self, r, pending);
            return false;
        },
        .function_type_expr => |ft| {
            for (ft.param_types) |pt| if (compositeRhsReferencesPending(self, pt, pending)) return true;
            if (ft.return_type) |r| return compositeRhsReferencesPending(self, r, pending);
            return false;
        },
        .parameterized_type_expr => |pt| {
            for (pt.args) |arg| if (compositeRhsReferencesPending(self, arg, pending)) return true;
            return false;
        },
        else => return false,
    }
}

fn pendingTypeAlias(self: *Lowering, name: []const u8, pending: *const std.AutoHashMap(imports.DeclId, void)) bool {
    const environment = self.current_environment orelse return false;
    var resolver = self.resolver();
    const authors = resolver.collectVisibleAuthors(name, environment, .user_bare_flat);
    defer if (authors.flat.len > 0) self.alloc.free(authors.flat);
    const selected = authors.own orelse (if (authors.flat.len == 1) authors.flat[0] else return false);
    return pending.contains(selected.id);
}

/// Report the precise per-element diagnostic for a composite-alias RHS that
/// resolved (transitively) to `.unresolved`. Walks the RHS shape to the FIRST
/// offending leaf and emits
/// at that leaf's own span — a `..pack` spread (no pack binding at a top-level
/// alias), an unresolvable array dimension (precise too-large/negative message
/// via `reportDimError` where the fold pins it down), or an element/pointee/
/// param/return that does not name a type. Returns after the first report so a
/// single alias emits one located error, not a cascade.
fn reportCompositeAliasElement(self: *Lowering, cd: *const ast.ConstDecl, node: *const Node) void {
    const d = self.diagnostics orelse return;
    switch (node.data) {
        .spread_expr => d.addFmt(.err, node.span, "type alias '{s}' could not be resolved: a `..pack` spread element needs a pack binding, which a top-level alias never has", .{cd.name}),
        .tuple_type_expr => |tt| {
            for (tt.field_types) |ft| {
                if (typeCarriesUnresolved(&self.module.types, self.resolveTypeWithBindings(ft)))
                    return reportCompositeAliasElement(self, cd, ft);
            }
            d.addFmt(.err, node.span, "type alias '{s}' could not be resolved: a tuple element is not a resolvable type", .{cd.name});
        },
        .array_type_expr => |at| {
            const len_node = at.length orelse return;
            // Precise dimension message where the fold pins it down: an
            // oversized / negative / non-integral constant gets the same
            // located `reportDimError` the direct form (`a : [N]T`) does
            // (the stateful resolver poisons those to `.unresolved` WITHOUT
            // a message of its own). A genuinely NON-CONST dim (`[get()]`),
            // by contrast, was ALREADY reported by the stateful resolve in
            // `registerCompositeAlias` ("array dimension must be a compile-
            // time integer constant", matching the direct form) — so recurse
            // only into the ELEMENT here, never re-emitting a dim message,
            // which would duplicate the resolver's.
            const dim = type_bridge.foldArrayDim(len_node, &self.module.types, &self.program_index);
            switch (dim) {
                .too_large, .below_min, .non_integral_float => return program_index_mod.reportDimError(d, len_node.span, dim),
                else => {},
            }
            if (typeCarriesUnresolved(&self.module.types, self.resolveTypeWithBindings(at.element_type)))
                return reportCompositeAliasElement(self, cd, at.element_type);
            // Dim already diagnosed by the resolver; nothing to add.
        },
        .slice_type_expr => |st| reportCompositeAliasElement(self, cd, st.element_type),
        .optional_type_expr => |ot| reportCompositeAliasElement(self, cd, ot.inner_type),
        .pointer_type_expr => |pt| reportCompositeAliasElement(self, cd, pt.pointee_type),
        .many_pointer_type_expr => |mp| reportCompositeAliasElement(self, cd, mp.element_type),
        .function_type_expr => |ft| {
            for (ft.param_types) |pt| {
                if (typeCarriesUnresolved(&self.module.types, self.resolveTypeWithBindings(pt)))
                    return reportCompositeAliasElement(self, cd, pt);
            }
            if (ft.return_type) |rt| {
                if (typeCarriesUnresolved(&self.module.types, self.resolveTypeWithBindings(rt)))
                    return reportCompositeAliasElement(self, cd, rt);
            }
            d.addFmt(.err, node.span, "type alias '{s}' could not be resolved: a function-type element is not a resolvable type", .{cd.name});
        },
        .closure_type_expr => |ct| {
            for (ct.param_types) |pt| {
                if (typeCarriesUnresolved(&self.module.types, self.resolveTypeWithBindings(pt)))
                    return reportCompositeAliasElement(self, cd, pt);
            }
            if (ct.return_type) |rt| {
                if (typeCarriesUnresolved(&self.module.types, self.resolveTypeWithBindings(rt)))
                    return reportCompositeAliasElement(self, cd, rt);
            }
            d.addFmt(.err, node.span, "type alias '{s}' could not be resolved: a closure-type element is not a resolvable type", .{cd.name});
        },
        // A bare name leaf that failed to resolve — the unknown-type checker
        // owns the "unknown type 'X'" diagnostic; here we surface the generic
        // alias failure at the leaf so the poison never ships silently.
        else => d.addFmt(.err, node.span, "type alias '{s}' could not be resolved: '{s}' does not name a type", .{ cd.name, nodeTypeLeafName(node) orelse "<element>" }),
    }
}

/// The bare type-name spelled at a leaf node, for the fallback element
/// diagnostic; null for non-name nodes.
fn nodeTypeLeafName(node: *const Node) ?[]const u8 {
    return switch (node.data) {
        .type_expr => |te| te.name,
        .identifier => |id| id.name,
        else => null,
    };
}

/// Resolve a COMPOSITE-alias RHS STATEFULLY and register it: tuple, array,
/// slice, optional, pointer, many-pointer, function, closure. The stateful
/// `resolveTypeWithBindings` is the same resolver the inline annotation form
/// (`x : [2]List(i64)`, `x : Tuple(a: List(i64), b: string)`) uses, so
/// generic-instantiation elements instantiate for real instead of stubbing
/// into an empty nominal with a lying `@sizeOf`, and a LATER-declared element
/// (`A :: [2]B; B :: i64`) is ADOPTED once the fixpoint reaches it, never
/// left as a permanent size-0 stub.
/// A dirty RHS (transitively carrying `.unresolved` — bad dims, unbound
/// generics, undeclared names, `..pack` spreads) poisons the alias with
/// `.unresolved` (clean follow-ons at every use) via
/// `reportCompositeAliasElement`, never a lying layout. Registration also
/// rejects the alias NAME having been stub-bound ABOVE its declaration (an
/// earlier fn signature / struct field resolved the name before this decl
/// registered; the stub is adopted only by nominal decls, so that earlier
/// binder would keep a permanently-wrong empty layout, surfaced as a located
/// diagnostic instead of an LLVM verifier dump).
fn registerCompositeAlias(self: *Lowering, cd: *const ast.ConstDecl, source: ?[]const u8) void {
    const ty = self.resolveTypeWithBindings(cd.value);
    if (!typeCarriesUnresolved(&self.module.types, ty)) {
        // TUPLE aliases only: an EMPTY-STRUCT entry already under
        // the alias's own name means an earlier reference (fn signature /
        // struct field) resolved the name before this registration and bound
        // a never-adopted stub. For a STRUCTURAL TUPLE alias that stub keeps a
        // permanently-wrong empty layout, so reject loudly.
        // The other composite RHS kinds (function / closure / pointer / slice
        // / optional / array) do NOT hit this: a struct field / signature that
        // names such an alias above its decl (e.g. `bodyReadFn: BodyReadFn`
        // above `BodyReadFn :: (...) -> i64`) is patched by the struct/field
        // re-resolution machinery — a working forward-reference pattern the
        // stdlib http module relies on — so scoping the rejection to tuple
        // keeps it from firing on them. A genuine same-name type authored by
        // another module is a legal shadow, not a stub — excluded
        // via the raw import facts.
        if (cd.value.data == .tuple_type_expr) {
            const name_id = self.module.types.internString(cd.name);
            if (self.module.types.findByName(name_id)) |pre| {
                const pre_info = self.module.types.get(pre);
                if (pre_info == .@"struct" and pre_info.@"struct".fields.len == 0 and
                    !self.nameAuthoredAsTypeAnywhere(cd.name))
                {
                    if (self.diagnostics) |d|
                        d.addFmt(.err, cd.value.span, "tuple alias '{s}' is referenced above its declaration (an earlier signature or field bound an unresolvable placeholder); declare the tuple alias before its first use", .{cd.name});
                }
            }
        }
        self.putTypeAlias(self.declId(.{ .const_decl = cd }, source), cd.name, ty);
        return;
    }
    reportCompositeAliasElement(self, cd, cd.value);
    self.putTypeAlias(self.declId(.{ .const_decl = cd }, source), cd.name, .unresolved);
}

/// Fixpoint registration for COMPOSITE-type aliases whose elements reference
/// decls registered LATER in the scan (every composite
/// kind): `A :: [2]B; B :: i64;` /
/// `A :: Tuple(a: B, c: bool); B :: i64;` — A's in-loop registration was
/// deferred (resolving `B` then would mint a permanent stub); now that every
/// top-level name has been seen, re-probe readiness to a fixpoint.
/// Interleaved with `resolveForwardIdentifierAliases` so identifier aliases
/// OF composite aliases (`NT2 :: NT` above `NT`) and composite aliases OVER
/// identifier aliases converge in either declaration order. The LAST-CHANCE
/// round resolves through the stateful resolver even when the readiness
/// probe never turned true — covering its deliberate false-negatives
/// (builtin `@Vector` heads, value-const args) — gated on not referencing a
/// still-pending composite alias so a cycle member never resolves against a
/// minted stub of its peer. True leftovers are reference cycles: diagnosed
/// and poisoned, never registered with a stubbed member.
fn resolveCompositeAliases(self: *Lowering, decls: []const *const Node) void {
    // Round 1: readiness-gated fixpoint (no stub minting anywhere).
    var progressed = true;
    while (progressed) {
        progressed = false;
        for (decls) |decl| {
            const cd = compositeAliasConstDecl(decl) orelse continue;
            if (aliasResolved(self, &decl.data.const_decl)) continue;
            self.setDeclarationContext(decl);
            if (!typeNodeLeavesReady(self, cd.value, decl.source_file)) continue;
            registerCompositeAlias(self, cd, decl.source_file);
            progressed = true;
        }
        if (progressed) self.resolveForwardIdentifierAliases(decls);
    }
    // Round 2: last-chance fixpoint through the stateful resolver.
    progressed = true;
    while (progressed) {
        progressed = false;
        var still_pending = std.AutoHashMap(imports.DeclId, void).init(self.alloc);
        defer still_pending.deinit();
        for (decls) |decl| {
            const cd = compositeAliasConstDecl(decl) orelse continue;
            if (!aliasResolved(self, cd)) still_pending.put(self.declId(.{ .const_decl = cd }, decl.source_file), {}) catch {};
        }
        for (decls) |decl| {
            const cd = compositeAliasConstDecl(decl) orelse continue;
            if (aliasResolved(self, &decl.data.const_decl)) continue;
            self.setDeclarationContext(decl);
            if (compositeRhsReferencesPending(self, cd.value, &still_pending)) continue;
            registerCompositeAlias(self, cd, decl.source_file);
            _ = still_pending.remove(self.declId(.{ .const_decl = cd }, decl.source_file));
            progressed = true;
        }
        if (progressed) self.resolveForwardIdentifierAliases(decls);
    }
    // Leftovers: every remaining composite alias references a still-pending peer
    // (or itself) — a reference cycle. Diagnose + poison.
    for (decls) |decl| {
        const cd = compositeAliasConstDecl(decl) orelse continue;
        if (aliasResolved(self, &decl.data.const_decl)) continue;
        self.setDeclarationContext(decl);
        if (self.diagnostics) |d|
            d.addFmt(.err, cd.value.span, "type alias '{s}' could not be resolved: it participates in a composite-alias reference cycle (self-referential structural aliases are not supported; use a named struct for recursive shapes)", .{cd.name});
        self.putTypeAlias(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, .unresolved);
    }
}

fn aliasResolved(self: *Lowering, cd: *const ast.ConstDecl) bool {
    const id = self.declIdOf(.{ .const_decl = cd }) orelse return false;
    return self.program_index.get(.type_alias, id) != null;
}

/// Pass 2: Lower main function body and comptime side-effects.
pub fn lowerMainAndComptime(self: *Lowering, authored: []const *const Node) void {
    var namespaces = ast.DeclLists.init(self.alloc);
    defer namespaces.deinit();
    lowerMainAndComptimeIn(self, authored, &namespaces);
}

fn lowerMainAndComptimeIn(self: *Lowering, authored: []const *const Node, namespaces: *ast.DeclLists) void {
    const decls = ast.scopeDeclarations(self.alloc, authored) catch @panic("out of memory");
    for (decls) |decl| {
        // A `@run` body lowers in its OWN module's source context: `NAME :: @run f()` written in an imported module must
        // resolve a bare `f` from that module's flat imports, not the main
        // file's. Without this, `selectCallableAuthor` runs with the main
        // file's perspective and reports a genuine per-source author as
        // ambiguous. Mirrors `scanDecls` / `lowerDecls`, which already set
        // the source file per decl.
        self.setDeclarationContext(decl);
        switch (decl.data) {
            .const_decl => |cd| {
                if (cd.value.data == .fn_decl) {
                    // `@export` defines are roots: their purpose is external
                    // consumption (often never called from sx), so force-lower
                    // them like OS-called entry points — else lazy lowering
                    // leaves them as bodiless `declare` stubs.
                    if (isExportedEntryFunc(self, &cd.value.data.fn_decl, cd.name) or cd.value.data.fn_decl.extern_export == .export_ or isBuildRoot(self, cd.name)) {
                        if (self.isTestMode() and std.mem.eql(u8, cd.name, "main")) {
                            if (self.declFuncId(&cd.value.data.fn_decl)) |fid| {
                                self.lowerFunctionBodyInto(&cd.value.data.fn_decl, fid, "main");
                            } else {
                                self.lowerFunction(&cd.value.data.fn_decl, "main", false);
                            }
                        } else {
                            self.lazyLowerFunction(cd.name);
                        }
                    }
                } else if (cd.value.data == .comptime_expr) {
                    self.lowerComptimeGlobal(self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), &decl.data.const_decl);
                } else if (cd.value.data == .array_literal) {
                    lowerEvaluatedConstant(self, &decl.data.const_decl);
                }
            },
            .fn_decl => |fd| {
                if (isExportedEntryFunc(self, &decl.data.fn_decl, fd.name) or fd.extern_export == .export_) {
                    if (self.isTestMode() and std.mem.eql(u8, fd.name, "main")) {
                        if (self.declFuncId(&decl.data.fn_decl)) |fid| {
                            self.lowerFunctionBodyInto(&decl.data.fn_decl, fid, "main");
                        } else {
                            self.lowerFunction(&decl.data.fn_decl, "main", false);
                        }
                    } else {
                        self.lazyLowerFunction(fd.name);
                    }
                }
            },
            .var_decl => lowerRunGlobal(self, &decl.data.var_decl),
            .comptime_expr => |ct| {
                self.lowerComptimeSideEffect(ct.expr);
            },
            .namespace_decl => |ns| {
                if (self.main_file != null and namespaces.enter(ns.decls)) {
                    lowerMainAndComptimeIn(self, ns.decls, namespaces);
                }
            },
            // Top-level global asm: capture the verbatim template; it
            // is appended to the LLVM module at emit time (source order). The
            // template must be a comptime-known string (parser guarantees a
            // string node here).
            .asm_global => |ag| {
                if (ag.template.data == .string_literal) {
                    self.module.global_asm.append(self.alloc, ag.template.data.string_literal.raw) catch unreachable;
                } else if (self.diagnostics) |diags| {
                    diags.addFmt(.err, decl.span, "global asm template must be a compile-time-known string", .{});
                }
            },
            else => {},
        }
    }
}

pub fn lowerRetainedSameNameAuthors(self: *Lowering) void {
    const module_decls = self.program_index.decl_table orelse return;
    const main_env = self.environmentForSource(self.main_file orelse return).?;
    const main_file = module_decls.environment(main_env).source;
    const flat_graph = self.program_index.flat_import_graph orelse return;
    const main_flat_edges = flat_graph.get(main_file);

    for (module_decls.environments.items) |env| {
        const path = env.source;
        const is_eligible = std.mem.eql(u8, path, main_file) or
            (main_flat_edges != null and main_flat_edges.?.contains(path));
        if (!is_eligible) continue;

        var fn_it = env.names.iterator();
        while (fn_it.next()) |fn_entry| {
            const name = fn_entry.key_ptr.*;
            const fd = fnDeclOfRaw(module_decls.get(fn_entry.value_ptr.*).ref orelse continue) orelse continue;

            // A name with no bare winner is namespaced-only (`ns.fn`) — it
            // never participated in the flat merge, so it has no shadow to
            // lower. The author already owning the name-keyed slot (the
            // first-wins winner) lowers through the normal lazy path.
            const winner = self.program_index.lookup(.function, name) orelse continue;
            if (winner == fd) continue;

            // Only plain free functions get an out-of-line slot; generic /
            // extern / builtin / #compiler authors keep their existing
            // dispatch (mirrors lazyLowerFunction / declareFunction guards).
            if (!isPlainFreeFn(fd)) continue;

            _ = self.bareAuthorFuncId(fd, name, path);
        }
    }
}

/// Result of bare-call disambiguation over the author collector.
pub const BareCallee = union(enum) {
    /// Bind the call to this specific author, carried as the shared
    /// `SelectedFunc`: its `*FnDecl` + authoring source, FuncId
    /// materialized on demand. Every callee-signature decision in the call
    /// path (variadic packing, param typing, default expansion) reads the
    /// RESOLVED author from this one object — never a first-wins re-lookup
    /// by name.
    func: SelectedFunc,
    /// ≥2 distinct flat authors are reachable from the caller and none is
    /// the caller's own — the bare call can't pick one; require a qualifier.
    ambiguous,
    /// The visible author of the name is not a function — the caller's own
    /// declaration of any other kind, or a single flat author denoting a VALUE
    /// (a `var`, a literal const, or an alias chain terminating at one). The
    /// spelling means that declaration here, so the name-keyed function map
    /// must not answer for it; the reference resolves (or fails) through the
    /// ordinary value and type paths.
    not_callable,
    /// 0 or 1 reachable author, or the resolved author IS the existing
    /// bare-name winner — defer to the existing path, byte-for-byte.
    none,
};

pub const CallableKinds = enum {
    non_generic,
    all,
};

/// The single bare-call author object: the `*FnDecl` that defines
/// the call and the SOURCE file that authors it, kept together so the call
/// path has ONE source of truth for the callee. `materialized` holds the
/// author's FuncId once a site needs it; it is filled on demand by
/// `selectedFuncId` (→ `bareAuthorFuncId`), NOT during selection — so a
/// selection that only needs the decl (default-arg expansion), or a shadow
/// taken purely as a value, never lowers the first-wins winner.
pub const SelectedFunc = struct {
    decl: *const ast.FnDecl,
    source: []const u8,
    materialized: ?FuncId = null,
};

/// Outcome of the source-aware bare TYPE leaf (`selectNominalLeaf`).
/// The type-position analogue of `BareCallee`: the nominal author is selected
/// over the ONE graph-walk collector and resolved against the source-keyed
/// caches, never the global `findByName` first-match / global alias map.
pub const TypeHeadResolution = union(enum) {
    /// A builtin primitive, a registered named type, or a resolved alias.
    resolved: TypeId,
    /// A const author is visible but its alias target is not resolved yet —
    /// a forward identifier alias. Routes back into the existing
    /// `resolveForwardIdentifierAliases` fixpoint.
    /// `resolveNominalLeaf` keeps the empty-struct stub (the alias resolves on
    /// a later fixpoint round).
    pending,
    /// A flat-visible author DOES declare `name` as a type, but its TypeId
    /// slot is not registered yet — a forward / self / mutual reference
    /// resolved mid-registration (`next: *ArenaChunk`), or an extern /
    /// lazily-registered author with no `findByName` slot. `resolveNominalLeaf`
    /// keeps the empty-struct stub, which `internNamedTypeDecl` ADOPTS (key-
    /// stable `updatePreservingKey`) when the type registers — so the forward
    /// reference binds to the eventually-filled type. NOT an error: the author
    /// exists, it is simply not interned yet.
    forward,
    /// NO author anywhere declares `name` as a type, an alias, or a const —
    /// a genuinely-undeclared name (a typo, or a value parameter used as a
    /// type). `resolveNominalLeaf` poisons it with the `.unresolved` sentinel
    /// + an "unknown type" diagnostic, never a silently-fabricated 0-field
    /// struct (which would mis-size every downstream load / store). In the
    /// MAIN file the `UnknownTypeChecker` is the diagnostic authority (it owns
    /// scope context + value-param hints, and a valid unbound generic leaf
    /// like `-> T` on a template legitimately lands here), so the leaf keeps
    /// the empty-struct stub there and defers the diagnostic to the checker.
    undeclared,
    /// `name` IS a registered named type, but it is reachable from the
    /// querying module ONLY through a namespaced import (or over more than one
    /// flat hop) — not bare-visible over the single-hop direct flat-import set
    /// (the type analog of the bare-call visibility rule). The user must
    /// qualify it (`ns.Type`) or `@import` the declaring module directly.
    /// `resolveNominalLeaf` surfaces the "not visible" diagnostic and returns
    /// the `.unresolved` poison sentinel — NEVER the global `findByName` match
    /// (which would leak the type) and NEVER a silent empty-struct stub (which
    /// would mis-size it).
    not_visible,
    /// `name` is authored ONLY as `private` declarations in modules other
    /// than the querying source. Same gating strength as `.not_visible`
    /// (loud diagnostic + `.unresolved` poison, never the global registration
    /// leak), with wording that does not suggest an `@import` that would not
    /// help.
    private_elsewhere,
    /// The querying source's OWN author of `name` is not a type, and it hides
    /// a type of that name authored in another module. `resolveNominalLeaf`
    /// names the own declaration in its diagnostic and returns the
    /// `.unresolved` poison sentinel.
    not_a_type,
    /// ≥2 DISTINCT same-name type authors are flat-visible from the querying
    /// source and none is its own. The selection is genuinely
    /// ambiguous: `resolveNominalLeaf` emits a loud diagnostic and returns the
    /// `.unresolved` poison sentinel — never a silent first-/last-wins pick.
    ambiguous,
};

/// The exact FUNCTION an author denotes: a fn author is its own terminal; a
/// const ALIAS (`go :: target`, `go :: ns.target`) resolves through its chain —
/// each hop from the hop author's own source, cycles diagnosed once — to the
/// terminal declaration. Null when the chain terminates at a non-function or
/// does not resolve. The returned source is the TERMINAL author's module, so
/// the callee carries the visibility context of the body that runs.
pub fn callableAuthorFn(self: *Lowering, author: resolver_mod.RawAuthor) ?SelectedFunc {
    const terminal = self.followAliasChain(author) orelse return null;
    const fd = fnDeclOfRaw(terminal.raw) orelse return null;
    return .{ .decl = fd, .source = terminal.source };
}

/// TRUE when an author's alias chain terminates at a plain VALUE — a `var`, or
/// a const bound to a literal / expression. Such a spelling denotes that value
/// in this source, so a call on it can never mean a same-spelled function
/// authored elsewhere. Type-shaped terminals (named types, type aliases,
/// parameterized heads) are NOT value authors: the type-head paths own those
/// spellings in call position.
fn valueAuthor(self: *Lowering, author: resolver_mod.RawAuthor) bool {
    const terminal = self.followAliasChain(author) orelse return false;
    return switch (terminal.raw) {
        .var_decl => true,
        .const_decl => |cd| switch (cd.value.data) {
            .int_literal, .float_literal, .string_literal, .bool_literal, .char_literal, .array_literal, .struct_literal, .tuple_literal, .binary_op, .unary_op, .cast_expr => true,
            else => false,
        },
        else => false,
    };
}

/// TRUE when an author denotes nothing the scan binds as a type: a const
/// annotated with a value type, or an alias chain ending at a `var`, a
/// function, or a const whose value is no type. Such a spelling is never a
/// pending type alias.
pub fn authorNamesNoType(self: *Lowering, author: resolver_mod.RawAuthor) bool {
    if (typedValueConst(author.raw)) return true;
    const terminal = self.followAliasChain(author) orelse return false;
    return switch (terminal.raw) {
        .var_decl, .fn_decl => true,
        .const_decl => |cd| typedValueConst(terminal.raw) or !valueMayBindType(self, cd.value, terminal.source),
        else => false,
    };
}

/// The type a const author names: its registered alias, or its alias chain
/// resolved now, ahead of the declaration-order scan, so every consumer
/// interns the one canonical TypeId. Null when the chain reaches no type.
pub fn constAuthorType(self: *Lowering, author: resolver_mod.RawAuthor) ?TypeId {
    if (self.program_index.get(.type_alias, author.id)) |tid| return tid;
    return resolvePendingAliasType(self, author, author.raw.const_decl.name);
}

fn typedValueConst(raw: resolver_mod.RawDeclRef) bool {
    if (raw != .const_decl) return false;
    const annotation = raw.const_decl.type_annotation orelse return false;
    return !isTypeKeyword(annotation);
}

/// TRUE when a const value written in `source` has a shape the scan may bind
/// as a type: a type expression, an error-set composition, or a call whose
/// callee is not a function returning a value.
fn valueMayBindType(self: *Lowering, value: *const Node, source: []const u8) bool {
    return switch (value.data) {
        .type_expr, .parameterized_type_expr, .struct_decl, .enum_decl, .union_decl, .error_set_decl => true,
        .binary_op => mayBeErrorSet(self, value, source),
        .call => |call| if (calleeFn(self, call.callee, source)) |fd| fnReturnsTypeValue(fd) else true,
        else => isCompositeAliasRhs(value.data) or addrOfAliasRhs(value),
    };
}

/// The function a callee spelling names from `source`. A registered `@`
/// contract is its one program-wide declaration.
fn calleeFn(self: *Lowering, callee: *const Node, source: []const u8) ?*const ast.FnDecl {
    if (callee.data == .identifier) {
        const name = callee.data.identifier.name;
        if (contracts.isAtName(name) and contracts.find(name) != null) return self.program_index.lookup(.function, name);
    }
    const author = self.nameAuthor(callee, source) orelse return null;
    return (self.callableAuthorFn(author) orelse return null).decl;
}

/// TRUE when a `|` composition operand written in `source` may be an error
/// set: every leaf it reaches is an error set or a name that does not resolve.
fn mayBeErrorSet(self: *Lowering, operand: *const Node, source: []const u8) bool {
    var visiting: std.ArrayList(*const ast.ConstDecl) = .empty;
    defer visiting.deinit(self.alloc);
    return operandMayBeErrorSet(self, operand, source, &visiting);
}

/// A composition reached again through `visiting` is a cycle the binder
/// diagnoses, so it counts as a candidate.
fn operandMayBeErrorSet(self: *Lowering, operand: *const Node, source: []const u8, visiting: *std.ArrayList(*const ast.ConstDecl)) bool {
    switch (operand.data) {
        .error_set_decl => return true,
        .binary_op => |op| return op.op == .bit_or and
            operandMayBeErrorSet(self, op.lhs, source, visiting) and
            operandMayBeErrorSet(self, op.rhs, source, visiting),
        .identifier, .field_access => {},
        else => return false,
    }
    const author = self.nameAuthor(operand, source) orelse return true;
    const terminal = self.followAliasChain(author) orelse return true;
    const cd = switch (terminal.raw) {
        .error_set_decl => return true,
        .const_decl => |cd| cd,
        else => return false,
    };
    for (visiting.items) |seen| if (seen == cd) return true;
    visiting.append(self.alloc, cd) catch @panic("out of memory");
    return operandMayBeErrorSet(self, cd.value, terminal.source, visiting);
}

fn selectableFn(fd: *const ast.FnDecl, kinds: CallableKinds) bool {
    if (fd.body.data == .intrinsic_expr) return false;
    return switch (kinds) {
        .non_generic => fd.type_params.len == 0,
        .all => true,
    };
}

pub fn selectCallableAuthor(self: *Lowering, name: []const u8, environment: imports.EnvironmentId, kinds: CallableKinds) BareCallee {
    const winner = self.program_index.lookup(.function, name);
    var res = self.resolver();
    const set = res.collectVisibleAuthors(name, environment, .user_bare_flat);
    defer if (set.flat.len > 0) self.alloc.free(set.flat);

    if (set.own) |own_author| {
        const own = self.callableAuthorFn(own_author) orelse return .not_callable;
        if (winner != null and winner.? == own.decl) return .none;
        if (!selectableFn(own.decl, kinds)) return .none;
        return .{ .func = own };
    }

    var the_one: ?SelectedFunc = null;
    var count: usize = 0;
    for (set.flat) |fa| {
        const sel = self.callableAuthorFn(fa) orelse continue;
        if (!selectableFn(sel.decl, kinds)) continue;
        count += 1;
        if (count >= 2) return .ambiguous;
        the_one = sel;
    }
    const one = the_one orelse {
        if (set.own == null and set.flat.len == 1 and valueAuthor(self, set.flat[0])) return .not_callable;
        return .none;
    };
    if (winner != null and winner.? == one.decl) return .none;
    return .{ .func = one };
}

/// A type-alias RHS that is a builtin name (`i8`, `f64`, `usize`, …), or
/// null when the RHS is some other shape.
fn aliasRhsBuiltin(cd: *const ast.ConstDecl) ?TypeId {
    const name = switch (cd.value.data) {
        .type_expr => |te| te.name,
        .identifier => |id| id.name,
        else => return null,
    };
    return TypeResolver.resolvePrimitive(name);
}

/// Walk `author` through identifier alias hops until a builtin RHS. Depth-
/// capped; a cycle or a fork of two flat authors yields null.
fn resolveBuiltinAliasChain(
    self: *Lowering,
    author: resolver_mod.RawAuthor,
    depth: u8,
) ?TypeId {
    if (depth > 32) return null;
    if (author.raw != .const_decl) return null;
    const cd = author.raw.const_decl;
    if (aliasRhsBuiltin(cd)) |tid| return tid;
    const hop = switch (cd.value.data) {
        .identifier => |id| id,
        else => return null,
    };
    var res = self.resolver();
    const set = res.collectVisibleAuthors(hop.name, self.program_index.declaration(author.id).environment.?, .user_bare_flat);
    defer if (set.flat.len > 0) self.alloc.free(set.flat);
    const next = set.own orelse (if (set.flat.len == 1) set.flat[0] else null) orelse return null;
    return resolveBuiltinAliasChain(self, next, depth + 1);
}

fn resolvePendingGenericAlias(self: *Lowering, cd: *const ast.ConstDecl, source: []const u8) ?TypeId {
    const id = self.declId(.{ .const_decl = cd }, source);
    const errors_before = errorCount(self);
    const tmpl, const args = switch (cd.value.data) {
        .call => |*call_data| switch (self.selectGenericStructCallee(call_data.callee, call_data.callee.span)) {
            .template => |t| .{ t, call_data.args },
            .poisoned => {
                if (!self.expansion.awaiting() and errorCount(self) > errors_before) {
                    self.putTypeAlias(id, cd.name, .unresolved);
                    return .unresolved;
                }
                return null;
            },
            .not_generic => return null,
        },
        .parameterized_type_expr => |*pt| blk: {
            const pt_qualified = std.mem.indexOfScalar(u8, pt.name, '.') != null;
            const base_name = if (std.mem.lastIndexOfScalar(u8, pt.name, '.')) |dot| pt.name[dot + 1 ..] else pt.name;
            break :blk switch (self.selectGenericStructHead(base_name, if (pt_qualified) pt.name else null, pt_qualified, cd.value.span)) {
                .template => |t| .{ t, pt.args },
                .poisoned => {
                    if (!self.expansion.awaiting() and errorCount(self) > errors_before) {
                        self.putTypeAlias(id, cd.name, .unresolved);
                        return .unresolved;
                    }
                    return null;
                },
                .not_generic => return null,
            };
        },
        else => return null,
    };
    for (args, 0..) |arg, i| {
        if (i < tmpl.type_params.len and !tmpl.type_params[i].is_type_param) continue;
        if (!typeNodeLeavesReady(self, arg, source)) return null;
    }
    self.registerGenericStructAlias(cd, &tmpl, args);
    if (self.program_index.get(.type_alias, id)) |ty| return ty;
    if (!self.expansion.awaiting() and errorCount(self) > errors_before) {
        self.putTypeAlias(id, cd.name, .unresolved);
        return .unresolved;
    }
    return null;
}

fn resolvePendingAliasType(self: *Lowering, author: resolver_mod.RawAuthor, alias_name: []const u8) ?TypeId {
    if (self.held_decls.contains(author.id)) return null;
    if (resolveBuiltinAliasChain(self, author, 0)) |tid| {
        self.putTypeAlias(self.declId(author.raw, author.source), alias_name, tid);
        return tid;
    }
    const terminal = self.followAliasChain(author) orelse return null;
    if (self.held_decls.contains(terminal.id)) return null;

    if (terminal.raw == .protocol_decl) {
        const pd = terminal.raw.protocol_decl;
        // Parameterized protocols are compile-time templates, not runtime ABI
        // types, so they cannot satisfy a plain alias annotation here.
        if (pd.type_params.len > 0) return null;
        const saved_source = self.lexicalContext();
        self.setAuthorContext(terminal.id);
        self.protocolResolver().registerProtocolDecl(pd);
        self.restoreLexicalContext(saved_source);
    }

    const terminal_name: []const u8 = switch (terminal.raw) {
        .struct_decl => |d| d.name,
        .enum_decl => |d| d.name,
        .union_decl => |d| d.name,
        .error_set_decl => |d| d.name,
        .protocol_decl => |d| d.name,
        .open_set_decl => |d| d.name,
        .runtime_class_decl => |d| d.name,
        .const_decl => |d| d.name,
        .fn_decl, .var_decl, .namespace_decl => return null,
    };
    const tid: TypeId = switch (terminal.raw) {
        .const_decl => blk: {
            // `Name :: struct/enum/union/error { ... }` is a named type
            // definition wrapped by the surface `::`, not a type alias. Its
            // exact declaration slot is authoritative and must not be looked
            // up through the alias compatibility map.
            if (self.namedRefTid(terminal.raw, terminal_name)) |named| break :blk named;
            if (self.program_index.get(.type_alias, terminal.id)) |ty| break :blk ty;
            const cd = terminal.raw.const_decl;
            if (cd.value.data == .call or cd.value.data == .parameterized_type_expr) {
                const entry = self.resolving_type_aliases.getOrPut(terminal.id) catch @panic("out of memory");
                if (entry.found_existing) return null;
                defer _ = self.resolving_type_aliases.remove(terminal.id);
                const saved_context = self.lexicalContext();
                self.setAuthorContext(terminal.id);
                defer self.restoreLexicalContext(saved_context);
                if (resolvePendingGenericAlias(self, cd, terminal.source)) |ty| break :blk ty;
                return null;
            }
            if (!isCompositeAliasRhs(cd.value.data) and !addrOfAliasRhs(cd.value)) return null;
            const entry = self.resolving_type_aliases.getOrPut(terminal.id) catch @panic("out of memory");
            if (entry.found_existing) return null;
            defer _ = self.resolving_type_aliases.remove(terminal.id);
            const saved_context = self.lexicalContext();
            self.setAuthorContext(terminal.id);
            defer self.restoreLexicalContext(saved_context);
            if (!typeNodeLeavesReady(self, cd.value, terminal.source)) return null;
            registerCompositeAlias(self, cd, terminal.source);
            break :blk self.program_index.get(.type_alias, terminal.id).?;
        },
        else => self.namedRefTid(terminal.raw, terminal_name) orelse return null,
    };
    self.putTypeAlias(self.declId(author.raw, author.source), alias_name, tid);
    return tid;
}

/// THE source-aware bare TYPE leaf. The type-position analogue
/// of `selectCallableAuthor`: resolve a bare type name `name` referenced
/// from `from` by selecting its nominal author over the ONE graph-walk
/// collector (`resolver.collectVisibleAuthors`) and reading the alias from the
/// source-keyed cache (`type_aliases_by_source`) keyed by the
/// selected author's OWN source — never the global `findByName` first-match
/// nor the global `type_alias_map`.
///
/// `raw` is the backtick raw-identifier escape: a raw reference
/// bypasses the builtin classifier and resolves only through the nominal
/// author / alias path.
///
/// Generic / parameterized-protocol / `@Vector` / type-function heads never
/// reach this leaf — `resolveTypeWithBindings` owns those above the leaf
/// switch.
pub fn selectNominalLeaf(self: *Lowering, name: []const u8, environment: imports.EnvironmentId, raw: bool) TypeHeadResolution {
    const from = self.program_index.declarations().environment(environment).source;
    const table = &self.module.types;
    // Builtin primitive keyword — unless a raw escape routes the literal name
    // straight to nominal resolution.
    if (!raw) {
        if (TypeResolver.resolvePrimitive(name)) |id| return .{ .resolved = id };
    }
    // Structural string-forms that reach the leaf as a literal type-expr
    // name (`[:0]u8`, `[*]T`, `*T`, `?T`) carry NO nominal author —
    // they are wrappers, not declarations, so source-keying does not apply.
    // Resolve them through the stateless namer; only the bare nominal name
    // below goes through the collector.
    if (name.len > 0 and (name[0] == '[' or name[0] == '*' or name[0] == '?')) {
        return .{ .resolved = self.typeResolver().resolveName(name, raw) };
    }
    // A compiler-maintained `@` contract type resolves program-wide: the
    // registry admits exactly one canonical declaration of the name, so no
    // second author exists for a visibility rule to choose between.
    if (contracts.isAtName(name) and contracts.find(name) != null) {
        if (table.findByName(table.internString(name))) |existing| return .{ .resolved = existing };
    }
    // A local type in view hides every module author of its name.
    if (self.localTypeInView(name)) |local| if (std.mem.eql(u8, local.source, from)) {
        if (table.type_decl_tids.get(local.decl)) |tid| return .{ .resolved = tid };
    };
    // Bare nominal name. A bare TYPE name is visible iff a flat-import-
    // reachable module authors it AS A TYPE — and a TYPE author is EITHER a
    // named type (struct/enum/union/error-set/protocol/runtime class) OR a
    // type ALIAS (`Name :: <type>`, a `const_decl` whose value resolved to a
    // type, recorded in the `type_aliases_by_source`). Both kinds are gated
    // identically: `moduleTypeAuthor` is the SINGLE source of truth, so a
    // namespaced-only alias leaks no more than a namespaced-only named type,
    // and a flat-visible alias is never poisoned by an invisible same-name
    // named type (and vice-versa). A same-name flat VALUE/FUNCTION is
    // NOT a type author; a value-const (`N :: 7`) lives in
    // `module_consts_by_source`, never in `type_aliases_by_source`, so it is
    // correctly excluded too.
    //
    // The TYPE reachability here is SINGLE-HOP — `from`'s own author plus its
    // DIRECT flat-import edges (`flatTypeAuthorCount`), the same non-transitive
    // set the bare VALUE / FUNCTION / CONST leaves use (consistent with
    // 0706). A library template's INTERNAL type refs (`List.append`'s
    // `alloc: Allocator`) still resolve because every instantiation kind
    // (generic struct / fn / pack fn / param protocol / type fn) is
    // source-pinned to the template's defining module, so the query
    // originates THERE — where the type is a direct flat import — not at the
    // cross-module call site.
    const name_id = table.internString(name);
    const registered = table.findByName(name_id);

    if (self.program_index.decl_table == null) {
        if (registered) |existing| return .{ .resolved = existing };
        if (self.program_index.lookupInEnvironment(.type_alias, environment, name)) |tid| return .{ .resolved = tid };
        return .undeclared;
    }

    // Single graph-walk over flat imports: one `collectVisibleAuthors` call
    // replaces `moduleTypeAuthor` + `ownConstDeclIsPendingAlias` +
    // `flatTypeAuthorCount` + `forwardAliasOrUndeclared`.
    var res_walk = self.resolver();
    const author_set = res_walk.collectVisibleAuthors(name, environment, .user_bare_flat);
    defer if (author_set.flat.len > 0) self.alloc.free(author_set.flat);

    // 1a. Own type author wins outright (own-wins).
    if (author_set.own) |own| switch (own.raw) {
        .const_decl => {
            // Surface named definitions (`Name :: struct/enum/union/error`)
            // are raw const declarations, but semantically they are nominal
            // authors. Resolve the inner declaration identity before the
            // true-alias path; treating it as a pending alias fabricates an
            // unstamped nominal-0 stub and collapses same-name module types.
            if (constWrappedNamedTypeRef(own.raw.const_decl) != null) {
                if (self.namedRefTid(own.raw, name)) |tid| return .{ .resolved = tid };
                return .forward;
            }
            if (constAuthorType(self, own)) |tid| return .{ .resolved = tid };
            // Own alias not yet resolved: pending (own takes priority over any
            // flat author — prevents flat-preemption).
            if (!authorNamesNoType(self, own)) return .pending;
        },
        else => if (isNamedTypeKind(own.raw)) {
            if (self.namedRefTid(own.raw, name)) |tid| return .{ .resolved = tid };
            return .forward; // named type exists but slot not yet interned
        },
        // fn_decl / namespace_decl / a const naming no type: not a type
        // author, fall to flat walk
    };

    // 1b. Flat type authors (named types and resolved aliases only; pending
    //     flat aliases handled below).
    var found_tid: ?TypeId = null;
    var flat_type_count: usize = 0;
    var flat_has_unregistered = false;
    for (author_set.flat) |fa| {
        const is_type = switch (fa.raw) {
            .const_decl => constWrappedNamedTypeRef(fa.raw.const_decl) != null or
                self.program_index.get(.type_alias, fa.id) != null,
            else => isNamedTypeKind(fa.raw),
        };
        if (!is_type) continue;
        flat_type_count += 1;
        const fa_tid: ?TypeId = switch (fa.raw) {
            .const_decl => if (constWrappedNamedTypeRef(fa.raw.const_decl) != null)
                self.namedRefTid(fa.raw, name)
            else
                self.program_index.get(.type_alias, fa.id),
            else => self.namedRefTid(fa.raw, name),
        };
        if (fa_tid) |t| {
            if (found_tid) |f| {
                if (t != f) return .ambiguous;
            } else found_tid = t;
        } else {
            flat_has_unregistered = true;
        }
    }
    if (flat_type_count > 0) {
        if (found_tid) |t| return .{ .resolved = t };
        return .forward; // flat author exists but TypeId not yet registered
    }

    // 1c. Pending flat aliases (const_decl in a flat-imported module but not
    //     yet resolved as an alias in that source — the forward-alias fixpoint
    //     will settle these). A builtin RHS (`BOOL :: i8`) has no named
    //     terminal; intern the primitive so a signature that names the alias
    //     is that primitive.
    for (author_set.flat) |fa| {
        if (fa.raw == .const_decl) {
            if (constAuthorType(self, fa)) |tid| return .{ .resolved = tid };
            if (!authorNamesNoType(self, fa)) return .pending;
        }
    }

    // 2. A block-local type of `from` out of view resolves to the first
    //    registered type of its name. A block-local of a DIFFERENT source —
    //    e.g. an imported template's field naming a type the CALLER declared
    //    block-local — is NOT visible here.
    if (self.localTypeInSource(from, name)) {
        if (registered) |existing| return .{ .resolved = existing };
    } else if (self.localTypeInAnySource(name)) {
        return .undeclared; // local in another source; no pending alias possible here
    }

    // 2b. An own author that is not a type hides every other module's type of
    //     the name.
    if (author_set.own != null and (self.nameAuthoredAsTypeAnywhere(name) or nameAuthoredAsTypeOnlyPrivatelyElsewhere(self, name, from))) return .not_a_type;

    // 3. Authored as a TYPE (named OR alias) in some module, but NOT flat-
    //    import-reachable from `from` → reachable only over a namespace edge.
    if (self.nameAuthoredAsTypeAnywhere(name)) return .not_visible;

    // 3b. Authored ONLY privately in other modules: gate loudly. The global
    //     type-table registration must not fall open for a name whose every
    //     author is file-local somewhere else, and the main-file checker
    //     deferral of `.undeclared` would let the stub adopt the leaked type.
    if (nameAuthoredAsTypeOnlyPrivatelyElsewhere(self, name, from)) return .private_elsewhere;

    // 4. Not a cross-module type author. A registered generic type-param bound
    //    or fabricated empty-struct stub resolves ungated.
    if (registered) |existing| return .{ .resolved = existing };
    return .undeclared;
}

/// True when at least one module OTHER than `from` authors `name` as a
/// private declaration and no public author exists anywhere (a public author
/// would have been served by the earlier own/flat/not-visible steps).
fn nameAuthoredAsTypeOnlyPrivatelyElsewhere(self: *Lowering, name: []const u8, from: []const u8) bool {
    const decls = self.program_index.decl_table orelse return false;
    var any = false;
    var claims = decls.claimsOf(name);
    while (claims.next()) |claim| {
        const info = decls.get(claim.id);
        if (info.ref == null or info.visibility != .private) continue;
        if (std.mem.eql(u8, decls.environment(claim.environment).source, from)) continue;
        any = true;
    }
    return any;
}

/// TRUE iff `raw` declares a NAMED TYPE — struct / enum / union / error-set /
/// protocol / open set / runtime class. A `fn_decl`, a value-or-alias `const_decl`, and a
/// `namespace_decl` are NOT named types. A type ALIAS is a `const_decl`;
/// it is recognised via `type_aliases_by_source` separately from named types.
pub fn isNamedTypeKind(raw: resolver_mod.RawDeclRef) bool {
    return switch (raw) {
        .struct_decl, .enum_decl, .union_decl, .error_set_decl, .protocol_decl, .open_set_decl, .runtime_class_decl => true,
        .const_decl => |cd| constWrappedNamedTypeRef(cd) != null,
        .fn_decl, .var_decl, .namespace_decl => false,
    };
}

/// A surface named type definition written with `::` is represented in raw
/// import facts as a const declaration whose value is the actual nominal AST
/// declaration. Recover that declaration so source-aware type selection can
/// use `type_decl_tids`, exactly like a bare nominal declaration.
fn constWrappedNamedTypeRef(cd: *const ast.ConstDecl) ?resolver_mod.RawDeclRef {
    return switch (cd.value.data) {
        .struct_decl => .{ .struct_decl = &cd.value.data.struct_decl },
        .enum_decl => .{ .enum_decl = &cd.value.data.enum_decl },
        .union_decl => .{ .union_decl = &cd.value.data.union_decl },
        .error_set_decl => .{ .error_set_decl = &cd.value.data.error_set_decl },
        else => null,
    };
}

/// The per-decl nominal TypeId of a NAMED-type `RawDeclRef` author, or null
/// when its slot is not registered yet (a forward / self reference resolved
/// mid-registration → the caller yields the empty-struct stub). A
/// STRUCT resolves first through its `type_decl_tids` nominal identity
/// keyed by the raw-facts decl pointer, so two same-name struct authors in
/// different sources resolve to their OWN distinct TypeIds. A
/// `type_decl_tids` MISS falls back to the global `findByName` — correct for a
/// SINGLE-author struct registered via a non-`internNamedTypeDecl` path (a
/// `struct #compiler`, a protocol-backed struct, a generic instance) or before
/// it registers; a genuine same-name SHADOW always registers through
/// `internNamedTypeDecl` and so is in `type_decl_tids`, never reaching the
/// fallback. ENUM, UNION, OPEN-SET and nullary PROTOCOL declarations register
/// through `internNamedTypeDecl`, keyed by the raw-facts decl pointer. Before
/// that, a reference resolves to the slot the declaration registers in
/// (`unregisteredAuthorSlot`). Error-set declarations prefer their per-decl
/// slots; a runtime class resolves only through the slot
/// `reserveRuntimeClassType` gave it.
pub fn namedRefTid(self: *Lowering, ref: resolver_mod.RawDeclRef, name: []const u8) ?TypeId {
    const table = &self.module.types;
    return switch (ref) {
        .struct_decl => |d| (table.type_decl_tids.get(@ptrCast(d)) orelse table.findByName(table.internString(name))),
        .enum_decl => |d| (table.type_decl_tids.get(@ptrCast(d)) orelse unregisteredAuthorSlot(self, ref, name)),
        .union_decl => |d| (table.type_decl_tids.get(@ptrCast(d)) orelse unregisteredAuthorSlot(self, ref, name)),
        // Error sets carry per-decl nominal identity, so prefer
        // the own author's reserved TypeId over the name-keyed first-author
        // `findByName`. A set that was not decl-registered (no
        // `type_decl_tids` entry) falls back to the name lookup; one with no
        // members is the empty set, which no name keys.
        .error_set_decl => |d| (table.type_decl_tids.get(@ptrCast(d)) orelse
            if (d.tag_names.len == 0) table.errorSetType(.empty, &.{}) else table.findByName(table.internString(name))),
        .protocol_decl => |d| (table.type_decl_tids.get(@ptrCast(d)) orelse unregisteredAuthorSlot(self, ref, name)),
        .open_set_decl => |d| (table.type_decl_tids.get(@ptrCast(d)) orelse unregisteredAuthorSlot(self, ref, name)),
        .runtime_class_decl => |d| table.type_decl_tids.get(@ptrCast(d)),
        .const_decl => |d| if (constWrappedNamedTypeRef(d)) |inner| self.namedRefTid(inner, name) else null,
        .fn_decl, .var_decl, .namespace_decl => null,
    };
}

/// The slot that the enum, union, open-set or nullary protocol declaration
/// `ref` of `name` registers in, before it registers. Its nominal id is decided
/// here for its declaring environment (`authorNominalId`), so a same-name type
/// of another file or scope that registered first is never its slot, and one
/// that registers later is the shadow. An existing first-author stub or
/// `meta.declare` placeholder is returned unchanged; a `meta.define` collision
/// stays deferred to registration. Otherwise the slot is reserved here so a
/// forward alias or reference binds directly to the declaration's slot.
fn unregisteredAuthorSlot(self: *Lowering, ref: resolver_mod.RawDeclRef, name: []const u8) ?TypeId {
    const table = &self.module.types;
    const name_id = table.internString(name);
    const info: types.TypeInfo = switch (ref) {
        .enum_decl, .open_set_decl => .{ .@"enum" = .{ .name = name_id, .variants = &.{} } },
        .union_decl => .{ .@"union" = .{ .name = name_id, .fields = &.{} } },
        .protocol_decl => .{ .@"struct" = .{ .name = name_id, .fields = &.{}, .is_protocol = true } },
        else => unreachable,
    };
    if (ref == .protocol_decl and ref.protocol_decl.type_params.len > 0) return Lowering.existingFirstAuthorSlot(table, name_id, info);
    const author = self.declIdOf(ref) orelse return Lowering.existingFirstAuthorSlot(table, name_id, info);
    if (self.held_decls.contains(author)) return null;
    const decl = self.program_index.declaration(author);
    const nominal_id = self.authorNominalId(name_id, decl.environment, decl.source orelse self.main_file);
    if (nominal_id == 0) {
        if (Lowering.existingFirstAuthorSlot(table, name_id, info)) |existing| return existing;
        if (table.findByName(name_id)) |defined| if (table.meta_defined.contains(defined)) return null;
    }
    const reserved = table.internNominal(info, nominal_id);
    table.type_decl_tids.put(Lowering.rawNamedTypePtr(ref).?, reserved) catch @panic("out of memory");
    return reserved;
}

pub fn nameAuthoredAsTypeAnywhere(self: *Lowering, name: []const u8) bool {
    if (self.program_index.decl_table) |decls| {
        var claims = decls.claimsOf(name);
        while (claims.next()) |claim| {
            const info = decls.get(claim.id);
            if (info.visibility == .private) continue;
            if (isNamedTypeKind(info.ref orelse continue)) return true;
        }
    }
    return self.program_index.contains(.type_alias, name);
}

/// Record a name declared as a BLOCK-LOCAL type so the bare-TYPE gate never
/// mistakes it for a namespaced-only leak (see `local_type_names`). Keyed by the
/// declaring source (the function being lowered) so the local is visible only
/// within that source. The lexical scope records its declaration too, where it
/// hides a same-named module type or alias.
pub fn recordLocalTypeName(self: *Lowering, name: []const u8, decl: *const anyopaque) void {
    const src = self.current_source_file orelse self.main_file orelse return;
    if (self.scope) |scope| scope.type_names.put(name, .{ .source = src, .decl = decl }) catch @panic("out of memory");
    const gop = self.local_type_names.getOrPut(src) catch return;
    if (!gop.found_existing) gop.value_ptr.* = std.StringHashMap(void).init(self.alloc);
    gop.value_ptr.put(name, {}) catch {};
}

/// TRUE iff `name` is a block-local type declared in `source`.
pub fn localTypeInSource(self: *Lowering, source: []const u8, name: []const u8) bool {
    if (self.local_type_names.get(source)) |inner| return inner.contains(name);
    return false;
}

/// TRUE iff `name` is a block-local type declared in ANY source. A name that is a
/// local SOMEWHERE but not in the querying source is a cross-source local — not
/// visible from the querying source.
pub fn localTypeInAnySource(self: *Lowering, name: []const u8) bool {
    var it = self.local_type_names.valueIterator();
    while (it.next()) |inner| if (inner.contains(name)) return true;
    return false;
}

/// Whether the source `from` sees `name` as a value: a module-scope constant
/// or variable, or a function.
fn namesValueIn(self: *Lowering, name: []const u8, from: []const u8) bool {
    const env = self.environmentForSource(from);
    return self.program_index.lookupInEnvironment(.module_const, env, name) != null or
        self.program_index.lookupInEnvironment(.global, env, name) != null or
        self.program_index.lookupInEnvironment(.function, env, name) != null;
}

/// Resolve the bare TYPE leaf to a `TypeId` for `resolveTypeWithBindings`.
/// Routes through the source-aware `selectNominalLeaf`. `.pending` (forward
/// alias) and `.forward` (a real author not interned yet — self / forward /
/// extern reference) keep the empty-struct stub, which the type ADOPTS on
/// registration (`internNamedTypeDecl`). `.undeclared` (NO author anywhere)
/// is genuinely-undeclared: in a NON-main module — which the
/// `UnknownTypeChecker` trusts and never walks — the leaf is the only guard,
/// so it emits "unknown type" and poisons with `.unresolved` (never a silent
/// 0-field struct). In the MAIN file the checker owns the diagnostic (and a
/// valid unbound generic leaf legitimately reaches here), so the leaf keeps
/// the empty-struct stub. `.not_visible` / `.ambiguous` surface their own loud
/// diagnostic + `.unresolved`. When the source context is unwired
/// (`current_source_file` null — comptime / registration callers), there is no
/// querying module to collect from, so fall open to the stateless namer.
pub fn resolveNominalLeaf(self: *Lowering, name: []const u8, raw: bool, span: ?ast.Span) TypeId {
    const from = self.current_source_file orelse
        return self.typeResolver().resolveName(name, raw);
    return nominalLeafType(self, name, self.selectNominalLeaf(name, self.environmentForSource(from).?, raw), from, span);
}

/// The `TypeId` of the leaf `selectNominalLeaf` chose as seen from `from`.
/// Diagnostics report at `span` in the current source, which need not be `from`.
pub fn nominalLeafType(self: *Lowering, name: []const u8, leaf: TypeHeadResolution, from: []const u8, span: ?ast.Span) TypeId {
    switch (leaf) {
        .undeclared, .not_visible, .private_elsewhere, .pending, .forward => if (self.bareNameMissWaits(name)) return .unresolved,
        else => {},
    }
    return switch (leaf) {
        .resolved => |t| t,
        // A forward alias (`.pending`) or a forward / not-yet-interned named
        // author (`.forward`) — keep the empty-struct stub the type adopts
        // when it registers. A raw or non-raw bare name both land the same
        // stub here.
        .pending, .forward => self.module.types.forwardStub(self.module.types.internString(name)),
        // Genuinely undeclared: no type / alias / const author anywhere.
        .undeclared => {
            // The MAIN file is the `UnknownTypeChecker`'s domain — it emits
            // the canonical "unknown type" (with scope context + value-param
            // hints) and `hasErrors` halts before the stub reaches codegen,
            // and a valid unbound generic leaf (`-> T` on a template) also
            // lands here — so keep the empty-struct stub and do NOT double-report.
            // A NON-main (imported / library) module is checker-trusted, so
            // this leaf is the sole guard: emit + poison with `.unresolved`.
            const is_main = if (self.main_file) |mf| std.mem.eql(u8, from, mf) else true;
            if (is_main) return self.module.types.forwardStub(self.module.types.internString(name));
            if (self.diagnostics) |d| {
                if (namesValueIn(self, name, from))
                    d.addFmt(.err, span, "'{s}' is not a type", .{name})
                else
                    d.addFmt(.err, span, "unknown type '{s}'", .{name});
            }
            return .unresolved;
        },
        // Registered, but reachable only through a namespaced import: emit the
        // diagnostic at the reference and poison the result so no downstream
        // check (field access, size) trusts a leaked / mis-sized type.
        // `.unresolved` is poison-suppressed, so there is no secondary
        // "field not found" cascade.
        .not_visible => {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "type '{s}' is not visible; @import the module that declares it", .{name});
            return .unresolved;
        },
        // Same strength as not_visible; wording that doesn't recommend a
        // futile @import.
        .private_elsewhere => {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "type '{s}' is private to its declaring module", .{name});
            return .unresolved;
        },
        .not_a_type => {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "'{s}' names this module's own declaration, which is not a type", .{name});
            return .unresolved;
        },
        // ≥2 distinct same-name type authors flat-visible, none own: a
        // genuine collision the source can't disambiguate.
        // Emit a loud diagnostic and poison — never a silent first-/last-wins.
        .ambiguous => {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "type '{s}' is ambiguous: it is declared in multiple flat-imported modules; qualify the reference or remove the duplicate import", .{name});
            return .unresolved;
        },
    };
}

pub fn fnDeclOfRaw(ref: resolver_mod.RawDeclRef) ?*const ast.FnDecl {
    return switch (ref) {
        .fn_decl => |fd| fd,
        .const_decl => |cd| if (cd.value.data == .fn_decl) &cd.value.data.fn_decl else null,
        else => null,
    };
}

/// The `*StructDecl` a raw author wraps, or null when the author is not a
/// struct — a top-level `Box :: struct(...)` is recorded either as a bare
/// `struct_decl` RawDeclRef or a `const_decl` whose value is one, so both
/// unwrap to the same decl (mirrors `qualifiedStructTemplate`'s own-decl walk).
pub fn structDeclOfRaw(ref: resolver_mod.RawDeclRef) ?*const ast.StructDecl {
    return switch (ref) {
        .struct_decl => |sd| sd,
        .const_decl => |cd| if (cd.value.data == .struct_decl) &cd.value.data.struct_decl else null,
        else => null,
    };
}

/// The single bare-VISIBLE generic-struct author selected by
/// `bareVisibleStructDecl`: the `StructDecl` plus the source that DECLARED it.
pub const VisibleStructAuthor = struct {
    sd: *const ast.StructDecl,
    source: []const u8,
};

/// The suffix that distinguishes a `@set` accessor's EFFECTIVE method name from
/// the read name it shares with a same-name `@get`. `$` can never appear in an
/// sx identifier (it is the comptime-param sigil), so `len$set` is an
/// unmistakable, symbol-safe key that cannot collide with any user method name
/// — yet it keeps the getter under the plain `len`, so registration / mangling /
/// dispatch keep BOTH accessors of a get+set pair distinct. See
/// `accessorEffName` / `accessorNameMatches`.
pub const setter_eff_suffix = "$set";

/// The name a method is REGISTERED / MANGLED / DISPATCHED under: a `@set`
/// accessor is keyed as `name$set` so it never clobbers the same-name `@get`
/// (which keeps its plain `name`); every other method keeps its own name.
pub fn accessorEffName(self: *Lowering, fd: *const ast.FnDecl) []const u8 {
    if (!fd.is_set) return fd.name;
    return std.fmt.allocPrint(self.alloc, "{s}" ++ setter_eff_suffix, .{fd.name}) catch fd.name;
}

/// True when method `fd` is the one a name-keyed lookup for `query` should
/// resolve to. A `name$set` query resolves ONLY the `@set` accessor named
/// `name`; a plain `name` query resolves any NON-setter (a `@get` accessor or an
/// ordinary method), never a setter. This makes get/set coexistence
/// declaration-order-independent (the read query picks the getter, the
/// `…$set` write query picks the setter) without an overload table.
pub fn accessorNameMatches(fd: *const ast.FnDecl, query: []const u8) bool {
    if (std.mem.endsWith(u8, query, setter_eff_suffix)) {
        if (!fd.is_set) return false;
        return std.mem.eql(u8, fd.name, query[0 .. query.len - setter_eff_suffix.len]);
    }
    if (fd.is_set) return false;
    return std.mem.eql(u8, fd.name, query);
}

pub fn structMethodFn(sd: *const ast.StructDecl, method: []const u8) ?*const ast.FnDecl {
    for (sd.methods) |mn| {
        if (mn.data == .fn_decl and accessorNameMatches(&mn.data.fn_decl, method))
            return &mn.data.fn_decl;
    }
    return null;
}

/// Materialize (lower-on-demand) the FuncId for a selected call author,
/// caching into `sf.materialized`. Shadow-only: the winner owns the
/// name-keyed slot and lowers through the lazy path, so
/// `selectCallableAuthor` returns `.none` for it and this is never asked
/// to lower the winner. `sf.source` pins the author's own visibility
/// context. The slot is registered under the author's OWN declared name, not
/// the spelling that reached it: an `alias :: target` call would otherwise
/// register the terminal body under the ALIAS name and win that name-keyed
/// slot ahead of the real alias winner, whose own lazy lowering then resolves
/// to this body.
pub fn selectedFuncId(self: *Lowering, sf: *SelectedFunc) FuncId {
    if (sf.materialized) |fid| return fid;
    const fid = self.bareAuthorFuncId(sf.decl, sf.decl.name, sf.source);
    sf.materialized = fid;
    return fid;
}

/// The FuncId for a resolved bare-call author, ensuring its body is lowered.
/// Only ever called for a SHADOW (an author that is not the name-keyed
/// winner): the winner owns the name-keyed slot and lowers through the
/// normal lazy path, so `selectCallableAuthor` returns `.none` for it. A shadow
/// is declared a fresh same-name FuncId in its OWN module's visibility
/// context and its body lowered into that slot via the identity-
/// addressable `lowerFunctionBodyInto`. Idempotent: `lowered_fids` tracks
/// which slots already carry a body.
pub fn bareAuthorFuncId(self: *Lowering, fd: *const ast.FnDecl, name: []const u8, path: []const u8) FuncId {
    if (self.declFuncId(fd)) |fid| {
        if (fd.extern_export != .extern_ and !self.lowered_fids.contains(fid)) {
            self.lowered_fids.put(fid, {}) catch {};
            self.lowerFunctionBodyInto(fd, fid, name);
        }
        return fid;
    }
    const saved_src = self.lexicalContext();
    self.setCurrentEnvironment(self.functionEnvironment(fd) orelse self.environmentForSource(path));
    self.current_lexical_block = fd.body.lexical_block;
    self.declareFunction(fd, name);
    self.restoreLexicalContext(saved_src);
    const fid = self.declFuncId(fd).?;
    if (fd.extern_export != .extern_) {
        self.lowered_fids.put(fid, {}) catch {};
        self.lowerFunctionBodyInto(fd, fid, name);
    }
    return fid;
}

/// The same C SYMBOL declared more than once (two modules binding the same
/// libc function, or a rename colliding with an existing binding) shares the
/// first external-linkage registration, an `@extern` or an `@export`; an sx
/// function of that name is internal and never one. A CONFLICTING signature
/// is diagnosed, and the later declaration keeps a function of its own
/// signature: its calls and an `@export`'s body lower against the types it
/// declares, never against the first registration's. The diagnostic stops
/// the build, so the two functions of one symbol never reach the backend.
/// The C-variadic tail is part of that equality: a fixed prototype and a
/// variadic one are different ABIs. A return Pass 1h settles is not known
/// yet: the view shares the registration, and Pass 1h compares the returns.
/// True = shared; the caller must not declare again.
pub fn dedupeExternSymbol(self: *Lowering, fd: *const ast.FnDecl, name: []const u8, sym_name: StringId, params: []const Function.Param, ret_ty: TypeId, is_c_variadic: bool) bool {
    for (self.module.functions.items, 0..) |*func, i| {
        if (func.name != sym_name or func.linkage != .external) continue;
        const ret_waits = !self.returns_settled and (func.ret == .unresolved or ret_ty == .unresolved);
        var same = (ret_waits or self.module.types.sameType(func.ret, ret_ty)) and func.params.len == params.len and func.is_c_variadic == is_c_variadic;
        if (same) {
            for (func.params, params) |a, b| {
                if (!self.module.types.sameType(a.ty, b.ty)) {
                    same = false;
                    break;
                }
            }
        }
        if (same) {
            const fid = FuncId.fromIndex(@intCast(i));
            self.bindDeclFuncId(fd, fid);
            if (ret_waits) self.unsettled_views.append(self.alloc, .{ .fd = fd, .fid = fid, .name = name }) catch @panic("out of memory");
            return true;
        }
        if (self.diagnostics) |d|
            d.addFmt(.err, fd.body.span, "extern symbol '{s}' is already bound with a different signature; two views of one C symbol must declare identical types", .{self.module.types.getString(sym_name)});
        return false;
    }
    return false;
}

pub fn declareFunction(self: *Lowering, fd: *const ast.FnDecl, written_name: []const u8) void {
    const name = self.atScopedName(fd) orelse written_name;
    // One declaration is one function, so a module reached along two import
    // paths declares its functions once.
    if (self.declFuncId(fd)) |fid| {
        if (!self.expansion.awaiting() and self.speculative_signatures.remove(fid)) redeclareSignature(self, fd, fid);
        return;
    }
    defer if (self.expansion.awaiting()) if (self.declFuncId(fd)) |fid| self.speculative_signatures.put(fid, fd) catch @panic("out of memory");

    // An intrinsic body binds to the registry (`ir/intrinsics.zig`) by
    // (module, name). Validate here — above the generic-template guard, since
    // most intrinsics are `$T`-generic and would otherwise skip the check —
    // so an unregistered or wrong-arity declaration is a diagnostic at its own
    // span rather than a call-site failure in some later pass.
    if (fd.body.data == .intrinsic_expr) validateIntrinsicDecl(self, fd, name);
    if (fd.llvm_intrinsic != null) return lower_cpu.declareLlvmIntrinsic(self, fd, name);
    lower_cpu.validateCpuEnable(self, fd, name);
    self.refuseWin64Function(fd);
    if (fd.extern_export == .extern_) {
        const symbol = fd.extern_name orelse name;
        if (std.mem.startsWith(u8, symbol, "llvm.")) {
            if (self.diagnostics) |d| d.addFmt(.err, if (fd.name_span.end > 0) fd.name_span else fd.body.span, "an '@extern' cannot bind the LLVM intrinsic '{s}': declare it with '@intrinsic' in modules/std/arch", .{symbol});
            return;
        }
        claimImport(self, symbol, name, .code, if (fd.name_span.end > 0) fd.name_span else fd.body.span);
    }

    // Skip generic templates — they're monomorphized on demand, not declared as
    // extern. An explicitly-spelled cursor is validated first: an
    // uninstantiated template would otherwise never meet the boundary rules.
    if (fd.type_params.len > 0) {
        self.cursorTemplatePreflight(fd);
        for (fd.params) |p| self.checkTypeNodeNoInferredArray(p.type_expr);
        if (fd.return_type) |rt| self.checkTypeNodeNoInferredArray(rt);
        return;
    }

    // An inferred return is settled once every declaration, global type and
    // source site is registered (Pass 1h); a declaration made later infers at once.
    const settles_later = lower_returns.answersReturn(self, fd) and !self.returns_settled and
        fd.body.data != .intrinsic_expr and fd.extern_export != .extern_;
    const ret_ty: TypeId = if (settles_later) .unresolved else self.resolveReturnType(fd);
    defer if (settles_later) if (self.declFuncId(fd)) |fid| {
        self.unsettled_returns.append(self.alloc, .{ .fd = fd, .fid = fid, .name = name }) catch @panic("out of memory");
    };
    if (fd.extern_export == .extern_ and ret_ty == .unresolved) self.refuseUntypedReturn(fd, name, ret_ty);
    if (fd.return_type) |rtn| {
        _ = self.refuseValuelessProtocol(ret_ty, rtn.span, "declare a return of type");
        _ = self.refuseCursorEscape(ret_ty, rtn.span, "declare a return of type");
        _ = self.refuseCursorSignature(ret_ty, rtn.span);
    }

    // Extern declarations with a trailing variadic param map to the C
    // calling convention's `...` tail. Drop the variadic param from the
    // IR signature (it has no C-level slot) and set is_c_variadic.
    // `@extern` import: an external C symbol declared via the `@extern`
    // linkage attribute (empty-block placeholder body). C-ABI promotion +
    // declareExtern routing below; the optional `@extern(LIB, "csym")` lib/rename
    // axis is extern_lib/extern_name. (`@export` defines take the beginFunction
    // path, not here.) The `@import c` auto-synthesis also produces this shape.
    // An `evaluate`-mode intrinsic is declared-not-defined for the same reason an
    // `@extern` import is: the implementation lives outside the sx body — here, in
    // the VM handler the registry names.
    const is_extern_decl = fd.extern_export == .extern_ or
        isEvaluateIntrinsic(self, fd, name);
    // A `...` tail binds no parameter, so `fd.params` already holds exactly
    // the fixed parameters and nothing is stripped.
    var is_c_variadic = fd.is_c_variadic;
    var effective_params = fd.params;
    // A lib-less C-import with a C-variadic `...` tail: drop the trailing slice
    // param and set is_c_variadic (mirrored at the call site by
    // `packVariadicCallArgs`).
    if (is_extern_decl and fd.params.len > 0 and fd.params[fd.params.len - 1].is_variadic) {
        is_c_variadic = true;
        effective_params = fd.params[0..ast.fixedParamCount(fd.params)];
        // A dropped tail written as a type name must resolve to a slice.
        const tail = &fd.params[fd.params.len - 1];
        if (tail.type_expr.data != .slice_type_expr) _ = self.resolveParamType(tail);
    }

    const wants_ctx = self.funcWantsImplicitCtx(fd);
    var params = std.ArrayList(Function.Param).empty;
    if (wants_ctx) {
        params.append(self.alloc, .{
            .name = self.module.types.internString("__sx_ctx"),
            .ty = self.module.types.ptrTo(.void),
        }) catch unreachable;
    }
    for (effective_params, 0..) |p, i| {
        const pty = declaredParamType(self, fd, i);
        // `..$xs/P` is the comptime heterogeneous pack — each element keeps
        // its concrete type and calls monomorphize, so every kind takes part.
        if (!p.is_pack and !p.is_comptime)
            _ = self.refuseValuelessProtocol(pty, p.type_expr.span, "declare a parameter of type");
        // A body refuses its own `void` params as it binds them.
        if (is_extern_decl and pty == .void) _ = self.refuseVoidParam(p.name, p.type_expr);
        _ = self.refuseCursorParam(pty, p.type_expr.span, ast.isEffectiveCSignature(fd));
        _ = self.refuseCursorSignature(pty, p.type_expr.span);
        params.append(self.alloc, .{
            .name = self.module.types.internString(p.name),
            .ty = pty,
        }) catch unreachable;
    }

    // `@extern` declarations are external C symbols by definition — promote
    // them to @abi(.c) when the user didn't write it explicitly. This keeps
    // fn-ptr coercion type-safe: anything typed by name as `(args) -> ret` of an
    // `@extern` decl can be assigned to / passed as a `@abi(.c)` fn-pointer
    // without a call-convention mismatch.
    const cc: Function.CallingConvention = if (fd.abi == .win64) .win64 else if (is_extern_decl or ast.takesCConvention(fd)) .c else .default;

    // Symbol-name override: `@extern(… "csym")` / `@export("csym")` (fd.extern_name).
    // Declare under the C name and map the sx name → C name so call sites resolve
    // to the real symbol. For `@export` the stub is later promoted to a real
    // definition (the body lowers into this C-named function via lazyLowerFunction).
    const is_export_decl = fd.extern_export == .export_;
    const rename_c_name: ?[]const u8 = if (is_extern_decl or is_export_decl)
        fd.extern_name
    else
        null;
    if (rename_c_name) |c_name| {
        const c_name_id = self.module.types.internString(c_name);
        if (self.dedupeExternSymbol(fd, name, c_name_id, params.items, ret_ty, is_c_variadic)) {
            self.extern_name_map.put(name, c_name) catch {};
            return;
        }
        const fid = self.builder.declareExtern(c_name_id, params.items, ret_ty);
        const func = self.module.getFunctionMut(fid);
        func.call_conv = cc;
        func.source_file = self.current_source_file;
        func.is_c_variadic = is_c_variadic;
        func.has_implicit_ctx = wants_ctx;
        func.is_naked = (fd.abi == .naked);
        func.is_get = fd.is_get;
        func.is_set = fd.is_set;
        lower_cpu.applyFnDeclAttrs(self, fd, fid);
        self.extern_name_map.put(name, c_name) catch {};
        self.bindDeclFuncId(fd, fid);
        return;
    }

    const ir_name = if (isShadowedUserMain(self, fd, name))
        std.fmt.allocPrint(self.alloc, "__sx_user_main_{d}", .{self.module.functions.items.len}) catch "__sx_user_main"
    else
        name;
    const name_id = self.module.types.internString(ir_name);
    if (is_extern_decl and self.dedupeExternSymbol(fd, name, name_id, params.items, ret_ty, is_c_variadic)) return;
    const fid = self.builder.declareExtern(name_id, params.items, ret_ty);
    const func = self.module.getFunctionMut(fid);
    if (fd.extern_export == .none) {
        if (isExportedEntryFunc(self, fd, name)) claimExport(self, name, fd, name, .code, fd.name_span) else func.linkage = .internal;
    }
    func.call_conv = cc;
    func.source_file = self.current_source_file;
    func.is_c_variadic = is_c_variadic;
    func.has_implicit_ctx = wants_ctx;
    func.is_naked = (fd.abi == .naked);
    func.is_get = fd.is_get;
    func.is_set = fd.is_set;
    // An intrinsic has no symbol at all — the backend must not declare it.
    if (fd.body.data == .intrinsic_expr) {
        if (intrinsics.find(name, self.current_source_file)) |e| func.intrinsic = e.id;
    }

    // A non-generic `-> Type` builder is a comptime type constructor — only ever
    // evaluated at lowering time (`runComptimeTypeFunc`) to mint a type, never
    // called at runtime. Flag it `is_comptime` so its emitted body is dead: the
    // comptime-only `compiler`-library gate then permits welded calls inside it
    // (`register_type`/`declare_type`/`pointer_to`), exactly as in a @run/`::`
    // wrapper. Without this, a builder that calls a welded fn would be rejected
    // as "comptime-only fn called at runtime" even though it never runs at runtime.
    if (fnReturnsTypeValue(fd)) func.comptime_role = .type_builder;
    lower_cpu.applyFnDeclAttrs(self, fd, fid);
    self.bindDeclFuncId(fd, fid);
}

fn declaredParamType(self: *Lowering, fd: *const ast.FnDecl, i: usize) TypeId {
    // A synthesized protocol-default method carries an exact concrete
    // receiver registered before declaration. Its body/signature otherwise
    // belongs to the protocol module, where text-resolving `*Target` can
    // be invisible or select a different same-display-name declaration.
    if (i == 0) if (self.protocol_impl_receiver_types.get(fd)) |receiver| return receiver;
    return self.resolveParamType(&fd.params[i]);
}

/// Settle each queued declaration's inferred return under its own function
/// context. A body that lowered before this pass carries its return already.
/// Then each queued view of a C symbol whose return differs from the
/// registration it shares is declared again: the conflict is refused at the
/// view, and the view keeps a function of its own signature.
fn settleInferredReturns(self: *Lowering) void {
    self.returns_settled = true;
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    const saved_fc = self.current_runtime_class;
    defer self.current_runtime_class = saved_fc;
    var i: usize = 0;
    while (i < self.unsettled_returns.items.len) : (i += 1) {
        const unsettled = self.unsettled_returns.items[i];
        const func = self.module.getFunction(unsettled.fid);
        if (!func.is_extern or func.ret != .unresolved) continue;
        self.current_runtime_class = self.lookupObjcDefinedClassForMethod(unsettled.name);
        self.setFunctionContext(unsettled.fd);
        const ret = self.resolveReturnType(unsettled.fd);
        self.module.getFunctionMut(unsettled.fid).ret = ret;
    }
    self.unsettled_returns.deinit(self.alloc);
    self.unsettled_returns = .empty;
    for (self.unsettled_views.items) |view| {
        self.current_runtime_class = self.lookupObjcDefinedClassForMethod(view.name);
        self.setFunctionContext(view.fd);
        if (self.module.types.sameType(self.module.getFunction(view.fid).ret, self.resolveReturnType(view.fd))) continue;
        _ = self.fn_decl_fids.remove(self.declIdOf(.{ .fn_decl = view.fd }).?);
        declareFunction(self, view.fd, view.name);
    }
    self.unsettled_views.deinit(self.alloc);
    self.unsettled_views = .empty;
}

/// Resolve again the signature `fid` took while a fold waited.
fn redeclareSignature(self: *Lowering, fd: *const ast.FnDecl, fid: FuncId) void {
    const func = self.module.getFunctionMut(fid);
    const params = self.module.slice_arena.allocator().dupe(Function.Param, func.params) catch @panic("out of memory");
    for (params[@intFromBool(func.has_implicit_ctx)..], 0..) |*param, i| param.ty = declaredParamType(self, fd, i);
    func.params = params;
    func.ret = self.resolveReturnType(fd);
    if (self.expansion.awaiting()) self.speculative_signatures.put(fid, fd) catch @panic("out of memory");
}

/// Resolve again, against the decided declaration space, every signature a
/// waiting fold took that no later declaration resolved.
pub fn settleSpeculativeSignatures(self: *Lowering) void {
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    var it = self.speculative_signatures.iterator();
    while (it.next()) |entry| {
        self.setFunctionContext(entry.value_ptr.*);
        redeclareSignature(self, entry.value_ptr.*, entry.key_ptr.*);
    }
    self.speculative_signatures.clearRetainingCapacity();
}

/// Validate an intrinsic declaration against the registry. The registry IS the
/// allow-list: a name it does not carry has no handler anywhere, so accepting the
/// declaration would defer the failure to a call site (or, worse, to a recognizer
/// that silently does the wrong thing). Diagnose at the declaration span instead.
///
/// The binding key is (module, name) — `@sizeOf` is an intrinsic because
/// std/core.sx declares it, not because the name is magic. A same-named
/// declaration in another module is a different function and is rejected here.
fn validateIntrinsicDecl(self: *Lowering, fd: *const ast.FnDecl, name: []const u8) void {
    const span = if (fd.name_span.end != 0) fd.name_span else fd.body.span;
    const entry = intrinsics.find(name, self.current_source_file) orelse {
        // Registered under a DIFFERENT module? Then the name is real but this
        // declaration is in the wrong place — say so, rather than "unknown".
        if (intrinsics.find(name, null)) |other| {
            if (self.diagnostics) |d| d.addFmt(.err, span, "intrinsic '{s}' is declared by {s}, not by this module", .{ name, other.module });
        } else if (self.diagnostics) |d| {
            d.addFmt(.err, span, "unknown intrinsic '{s}'", .{name});
        }
        return;
    };
    if (fd.params.len != entry.arity) {
        if (self.diagnostics) |d| d.addFmt(.err, span, "intrinsic '{s}' expects {d} parameter{s}, declared with {d}", .{
            name, entry.arity, if (entry.arity == 1) @as([]const u8, "") else "s", fd.params.len,
        });
    }
}

/// An `evaluate`-mode intrinsic: a declaration the comptime evaluator services
/// itself (`Vm.callCompilerFn`) rather than one lowering folds or lowers to ops.
/// Declared-not-defined, like an `@extern` import — the VM handler IS the body.
///
/// The registry is the allow-list; `validateIntrinsicDecl` has already diagnosed
/// an unregistered or misplaced name against its own span, so this only asks
/// "which kind is it?" and never reports.
pub fn isEvaluateIntrinsic(self: *Lowering, fd: *const ast.FnDecl, name: []const u8) bool {
    if (fd.body.data != .intrinsic_expr) return false;
    const e = intrinsics.find(self.atScopedName(fd) orelse name, self.current_source_file) orelse return false;
    return e.mode == .evaluate;
}

/// The unified non-transitive `@import` visibility predicate, parameterized
/// by `VisibilityMode`. `isNameVisible` / `isCImportVisible` are thin
/// adapters over it.
///
pub fn isVisible(self: *Lowering, name: []const u8, vis: resolver_mod.VisibilityMode) bool {
    switch (vis) {
        // Registration / lazy lowering paths don't police user visibility.
        .lowering_internal => return true,
        // Transitive visibility is ProtocolResolver.findVisibleImpls' job;
        // this predicate is single-hop only.
        .impl_transitive => @panic("isVisible: transitive visibility is owned by findVisibleImpls"),
        .c_import_bare => {
            // Extern-C gate: only a lib-less C-import fn_decl is policed; a
            // library-bound `@extern(LIB)` decl (resolves via the named library,
            // not a module edge) or a non-extern body is unconditionally
            // visible. A lib-less `@extern` decl routes to `visibleOverEdges` so
            // a transitive reference gets the "C function not visible"
            // diagnostic, not the generic top-level-name wording (example 1228).
            const fd = self.program_index.lookup(.function, name) orelse return true;
            if (fd.extern_export != .extern_) return true;
            if (fd.extern_lib != null) return true;
            return self.visibleOverEdges(name);
        },
        .user_bare_flat => return self.visibleOverEdges(name),
    }
}

/// Run the per-file visibility walk over the flat-import edge set. Falls
/// open (visible) when the scoping infrastructure isn't wired (comptime
/// callers, directory imports without main_file, etc.). The caller is
/// responsible for restricting the check to names that ARE known top-level
/// decls; otherwise every local variable would be policed.
pub fn visibleOverEdges(self: *Lowering, name: []const u8) bool {
    const environment = self.current_environment orelse return true;
    if (self.program_index.decl_table == null or self.program_index.flat_import_graph == null) return true;
    var resolver = self.resolver();
    const authors = resolver.collectInContext(name, self.lookupContext(environment));
    defer self.alloc.free(authors.flat);
    return authors.distinctCount() != 0;
}

/// Check if a C-imported function is visible from the current source file.
/// Returns true for non-C functions (always visible) or if no scoping info
/// available. Byte-identical adapter over `isVisible`.
pub fn isCImportVisible(self: *Lowering, fn_name: []const u8) bool {
    return self.isVisible(fn_name, .c_import_bare);
}

/// Non-transitive `@import` visibility check for top-level decls.
/// Byte-identical adapter over `isVisible`.
pub fn isNameVisible(self: *Lowering, name: []const u8) bool {
    // A registered `@` contract resolves program-wide, exactly as its type
    // counterparts do: the registry admits one canonical declaration of the
    // name, so no second author exists for a visibility rule to choose between.
    if (contracts.isAtName(name) and contracts.find(name) != null) return true;
    return self.isVisible(name, .user_bare_flat);
}

/// Lazily lower a function body on demand. Called when lowerCall can't find
/// the function and the function index holds its declaration.
pub fn lazyLowerFunction(self: *Lowering, name: []const u8) void {
    // Already lowered?
    if (self.lowered_functions.contains(name)) return;

    // For sx-defined `@ObjcClass` methods, pin current_runtime_class
    // so `*Self` substitutions in resolveTypeWithBindings find the
    // state-struct type The inline body-lowering path
    // below re-resolves param types, so the context must be set
    // BEFORE any resolveReturnType / resolveParamType call.
    const saved_fc_lazy = self.current_runtime_class;
    defer self.current_runtime_class = saved_fc_lazy;
    if (self.lookupObjcDefinedClassForMethod(name)) |fcd| {
        self.current_runtime_class = fcd;
    }
    // No AST? (builtins, extern functions, or imported functions not in this file)
    const fd = self.program_index.lookup(.function, name) orelse return;
    // Extern declarations stay as extern stubs but need to be REGISTERED
    // in the current module so callers get a real FuncId. Without this,
    // a comptime-lowered function (e.g. `concat` from std.sx pulled into
    // a fresh ct_module via `evalComptimeString`) emits `.call` against a
    // FuncId that doesn't exist locally; the interp can't find the
    // extern target and silently no-ops instead of dispatching to libc.
    if (fd.extern_export == .extern_ or fd.llvm_intrinsic != null) {
        if (self.resolveFuncByName(name) == null) {
            self.declareFunction(fd, name);
            self.lowered_functions.put(name, {}) catch {};
        }
        return;
    }
    // Builtin bodies stay as compiler-handled — no extern stub needed.
    if (fd.body.data == .intrinsic_expr) return;
    if (fd.type_params.len > 0) return; // generics handled by monomorphization

    // Defer functions with type-category matches until all types are registered.
    // anyToString uses `match type { case slice: ... }` which compiles a switch
    // with type tags from resolveTypeCategoryTags. This must happen AFTER main is
    // fully lowered so all types ([]i32, List__i32, etc.) are in the TypeTable.
    if (!self.processing_deferred and std.mem.eql(u8, name, "anyToString")) {
        self.deferred_type_fns.append(self.alloc, name) catch {};
        return;
    }

    // Mark as lowered before lowering (prevents infinite recursion)
    self.lowered_functions.put(name, {}) catch {};

    // The body lowers into the function THIS declaration owns. A renamed
    // `@export("csym")` fn has no such slot under its sx name — it was declared
    // under its C symbol — so the module's symbol index answers for it.
    const search_name = self.extern_name_map.get(name) orelse name;
    const func_id = self.declFuncId(fd) orelse
        self.module.funcIdByName(self.module.types.internString(search_name));

    if (func_id) |fid| {
        self.lowerFunctionBodyInto(fd, fid, name);
        return;
    }

    var reentry = FnBodyReentry.enterKept(self);
    defer reentry.restore();
    self.setFunctionContext(fd);
    self.lowerFunction(fd, name, false);
}

/// Lower `fd`'s body into the SPECIFIC `fid` the caller names, promoting its
/// extern stub to a real function, so a shadowed same-name author fills its
/// own slot. Self-contained — the `FnBodyReentry` guard makes the nested
/// lowering transparent to any in-progress caller body — so it serves both
/// `lazyLowerFunction`'s name-keyed found path and the out-of-line
/// `lowerRetainedSameNameAuthors` pass.
pub fn lowerFunctionBodyInto(self: *Lowering, fd: *const ast.FnDecl, fid: FuncId, name: []const u8) void {
    // Synthesized protocol defaults execute in their declaring impl's method
    // domain: `self.required()` must call that exact protocol requirement even
    // when the concrete type has a same-named inherent method. Recompute the
    // domain at EVERY function-body entry. This both activates it for a default
    // reached through any lowering path and clears an outer default's domain
    // while lazily lowering a nested ordinary/explicit method body.
    const saved_protocol_default_dispatch = self.protocol_default_dispatch;
    self.protocol_default_dispatch = self.protocolDefaultDispatchDomain(fd);
    defer self.protocol_default_dispatch = saved_protocol_default_dispatch;

    // objc-defined-class method context for `*Self` substitution ;
    // the resolveReturnType / resolveParamType calls below consult it.
    const saved_fc = self.current_runtime_class;
    defer self.current_runtime_class = saved_fc;
    if (self.lookupObjcDefinedClassForMethod(name)) |fcd| {
        self.current_runtime_class = fcd;
    }

    var reentry = FnBodyReentry.enterCached(self);
    defer reentry.restore();

    const saved_fn_decl = self.current_fn_decl;
    defer self.current_fn_decl = saved_fn_decl;
    self.current_fn_decl = fd;

    // Pin the function's OWN source BEFORE resolving the return type, so a
    // same-name shadowed type in the signature resolves against THIS
    // function's module rather than the caller's (which, importing two
    // same-name authors, would be ambiguous). Param types below already
    // resolve after this point.
    const func = &self.module.functions.items[@intFromEnum(fid)];
    self.setFunctionContext(fd);

    // `@extern` imports are pure declarations — never promote the stub to a real
    // function or lower the (empty placeholder) body. Mirrors the declare-only
    // handling in lowerFunction / lazyLowerFunction. An `evaluate` intrinsic is
    // declare-only too — the VM handler is the impl.
    if (fd.extern_export == .extern_ or fd.llvm_intrinsic != null or isEvaluateIntrinsic(self, fd, name)) return;

    const ret_ty = self.resolveReturnType(fd);

    if (!func.is_extern) {
        // Already promoted (e.g., via lowerComptimeDeps) — skip.
        return;
    }
    const stub = func.*;
    self.module.promoteStub(fid);
    func.ret = ret_ty;
    // `@export` defines force external linkage + C ABI.
    func.linkage = if (isExportedEntryFunc(self, fd, name) or fd.extern_export == .export_) .external else .internal;
    if (ast.takesCConvention(fd)) func.call_conv = types.TypeInfo.CallConv.ofDecl(fd);
    // IR params = AST params + 1 if the function carries `__sx_ctx` at slot 0.
    const ctx_slots: usize = if (func.has_implicit_ctx) 1 else 0;
    std.debug.assert(func.params.len == fd.params.len + ctx_slots);
    _ = self.builder.enterFunction(fid);

    // Create entry block
    const entry_name = self.module.types.internString("entry");
    const entry = self.builder.appendBlock(entry_name, &.{});
    self.builder.switchToBlock(entry);

    // Create scope and bind params
    var scope = Scope.init(self.alloc, null, &self.next_binding_id);
    defer scope.deinit();
    self.scope = &scope;

    // The implicit `__sx_ctx` param (when present) lives at slot 0; user
    // params shift by one. `current_ctx_ref` is bound to slot 0 so call-site
    // lowering can prepend it to every sx-to-sx call. For OS-called entry
    // points (main / JNI hooks) there's no ctx param — synthesise
    // `&kDefaultContext` and bind `current_ctx_ref` to its address.
    const wants_ctx = self.funcWantsImplicitCtx(fd);
    const saved_ctx_ref = self.current_ctx_ref;
    defer self.current_ctx_ref = saved_ctx_ref;
    const user_param_base: u32 = if (wants_ctx) 1 else 0;
    if (wants_ctx) self.current_ctx_ref = Ref.fromIndex(0);

    // An `@abi(.naked)` (naked) function has no frame: its params arrive in ABI
    // registers and are read directly by the asm body (e.g. `swapContext`'s
    // `from`/`to`). Spilling them to allocas would (a) need a frame and (b) emit
    // `store i64 %0, …` — "cannot use argument of naked function" (LLVM verifier).
    // Leave the LLVM args declared-but-unused (the verifier allows that); the asm
    // references the registers.
    if (fd.abi != .naked) for (fd.params, 0..) |p, i| {
        // Protocol impl declarations already resolved their receiver in the
        // concrete target's authoring domain. In particular, a synthesized
        // default body belongs to the protocol module, so resolving its
        // synthetic `self: *Target` again here could cross-bind a same-name
        // target from another module. Reuse that exact declared receiver type.
        const pty = if (i == 0)
            self.protocol_impl_receiver_types.get(fd) orelse self.resolveParamType(&p)
        else
            self.resolveParamType(&p);
        const param_ref = Ref.fromIndex(@intCast(i + user_param_base));
        if (self.module.types.isCVariadicCursor(pty)) {
            scope.put(p.name, .{ .ref = self.bindBoundaryCursorParam(param_ref, pty), .ty = pty, .is_alloca = true, .borrowed_cursor = true });
            continue;
        }
        if (pty == .void) {
            self.bindVoidParam(p.name, p.type_expr, param_ref);
            continue;
        }
        const slot = self.builder.alloca(pty);
        self.builder.store(slot, param_ref);
        scope.put(p.name, .{ .ref = slot, .ty = pty, .is_alloca = true });
    };

    // Named multi-return (`-> (x: A, y: B)`): bind the slots as in-scope locals
    // for the body to assign; `lowerFunctionBody` synthesizes the implicit return.
    const saved_nrn = self.named_return_names;
    const saved_nrd = self.named_return_defaults;
    self.named_return_names = null;
    self.named_return_defaults = null;
    defer {
        self.named_return_names = saved_nrn;
        self.named_return_defaults = saved_nrd;
    }
    if (fd.abi != .naked) self.bindNamedReturnSlots(fd, ret_ty, &scope);

    // Inbound entry points + @abi(.c) sx functions: bind current_ctx_ref
    // to the static default before any user code runs. A naked function's
    // body is its asm alone: it has no context.
    if (fd.abi == .naked) {
        self.current_ctx_ref = Ref.none;
    } else if (!wants_ctx and self.implicit_ctx_enabled) {
        if (self.program_index.lookup(.global, "kDefaultContext")) |dctx_gi| {
            self.current_ctx_ref = self.builder.emit(.{ .global_addr = dctx_gi.id }, self.module.types.ptrTo(.void));
        }
    }
    emitStartBindings(self, fd, name);

    const saved_pcr = self.pending_callable_return;
    const saved_fcr = self.fixed_callable_ret;
    defer {
        self.pending_callable_return = saved_pcr;
        self.fixed_callable_ret = saved_fcr;
    }
    const saved_forming = self.forming_instance;
    defer self.forming_instance = saved_forming;
    self.forming_instance = lower_returns.formingInstance(self, fd);
    var return_binders = installReturnBinder(self, fd, ret_ty);
    defer return_binders.exit();
    if (lower_cpu.enablesForeignArch(self, fd)) self.builder.emitUnreachable() else self.lowerFunctionBody(fd.body, ret_ty, lower_returns.valueAnswersReturn(self, fd));
    if (!self.expansion.awaiting()) self.refuseUntypedReturn(fd, name, ret_ty);

    self.builder.finalize();
    self.declaredBodyEnded(fid, stub, name);
}

/// Lower a single function declaration.
pub fn lowerFunction(self: *Lowering, fd: *const ast.FnDecl, name: []const u8, is_imported: bool) void {
    const saved_context = self.lexicalContext();
    defer self.restoreLexicalContext(saved_context);
    self.setFunctionContext(fd);
    // For sx-defined `@ObjcClass` methods (qualified `<Class>.<method>`),
    // set `current_runtime_class` so `*Self` substitutions through
    // `resolveTypeWithBindings` find the state-struct type
    // Save+restore — function lowering can re-enter.
    const saved_fc = self.current_runtime_class;
    defer self.current_runtime_class = saved_fc;
    if (self.lookupObjcDefinedClassForMethod(name)) |fcd| {
        self.current_runtime_class = fcd;
    }

    const saved_fn_decl = self.current_fn_decl;
    defer self.current_fn_decl = saved_fn_decl;
    self.current_fn_decl = fd;

    const name_id = self.module.types.internString(name);
    const ret_ty = self.resolveReturnType(fd);

    const wants_ctx = self.funcWantsImplicitCtx(fd);

    // Build param list. `Function.init` borrows the slice (it does not
    // dupe), so this storage must outlive the local — build it in the
    // module's slice arena (freed at module deinit) rather than via
    // `self.alloc`, which would leak (Function.deinit never frees params).
    const param_alloc = self.module.slice_arena.allocator();
    var params = std.ArrayList(Function.Param).empty;
    if (wants_ctx) {
        params.append(param_alloc, .{
            .name = self.module.types.internString("__sx_ctx"),
            .ty = self.module.types.ptrTo(.void),
        }) catch unreachable;
    }
    for (fd.params) |p| {
        const pty = self.resolveParamType(&p);
        params.append(param_alloc, .{
            .name = self.module.types.internString(p.name),
            .ty = pty,
        }) catch unreachable;
    }

    // An intrinsic body needs no lowering — the compiler is the implementation.
    // `@extern` imports are declare-only too (empty placeholder body).
    if (fd.body.data == .intrinsic_expr or
        fd.extern_export == .extern_ or fd.llvm_intrinsic != null)
    {
        // Already declared by scanDecls/declareFunction (which handles #extern renames)
        return;
    }

    // Skip generic functions (they have type parameters and are templates, not concrete)
    if (fd.type_params.len > 0) {
        const fid = self.builder.declareExtern(name_id, params.items, ret_ty);
        self.module.getFunctionMut(fid).has_implicit_ctx = wants_ctx;
        return;
    }

    // Imported functions: declare as extern (don't lower bodies from other files)
    if (is_imported) {
        const fid = self.builder.declareExtern(name_id, params.items, ret_ty);
        self.module.getFunctionMut(fid).has_implicit_ctx = wants_ctx;
        return;
    }

    const func_id = self.builder.beginFunction(
        name_id,
        params.items,
        ret_ty,
    );
    self.builder.currentFunc().has_implicit_ctx = wants_ctx;
    lower_cpu.applyFnDeclAttrs(self, fd, func_id);
    // Record the declaring source so the function carries its own module
    // for diagnostics/emit and for any later `lazyLowerFunction` re-entry
    // that switches to `func.source_file`. The caller sets
    // `current_source_file` to the decl's source before lowering.
    self.builder.currentFunc().source_file = self.current_source_file;

    // Set linkage. Default for fn defs is `internal` (LLVM DCE-friendly,
    // matches C `static`). isExportedEntryName lists the names the OS
    // loader calls — `main`, Android NativeActivity hooks — which must
    // stay externally visible.
    // `@export` defines force external linkage alongside
    // the OS-called entry points.
    if (isExportedEntryFunc(self, fd, name) or fd.extern_export == .export_) {
        self.builder.currentFunc().linkage = .external;
    }

    // Set calling convention. `@export` defines promote to C ABI (gap ii).
    if (ast.takesCConvention(fd)) {
        self.builder.currentFunc().call_conv = types.TypeInfo.CallConv.ofDecl(fd);
    }

    // Create entry block
    const entry_name = self.module.types.internString("entry");
    const entry = self.builder.appendBlock(entry_name, &.{});
    self.builder.switchToBlock(entry);

    // Create scope and bind params. A NESTED `::` static fn (lowered while an
    // enclosing body's scope is still current) keeps its parent chain so
    // sibling nested fns + comptime consts resolve, but is flagged a fn
    // boundary: a plain value binding read across it is an enclosing
    // local/param/const the static fn has no env to reach, and the identifier
    // site diagnoses it instead of emitting a dead Ref.
    var scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
    scope.boundary = if (self.scope != null) .nested_fn else .none;
    defer scope.deinit();
    self.scope = &scope;
    defer self.scope = scope.parent;

    // Implicit `__sx_ctx` at slot 0 when funcWantsImplicitCtx is true;
    // user params shift by one. Bind `current_ctx_ref` for call-site
    // forwarding inside the body.
    const wants_ctx_lf = self.funcWantsImplicitCtx(fd);
    const saved_ctx_ref_lf = self.current_ctx_ref;
    defer self.current_ctx_ref = saved_ctx_ref_lf;
    const user_param_base_lf: u32 = if (wants_ctx_lf) 1 else 0;
    if (wants_ctx_lf) self.current_ctx_ref = Ref.fromIndex(0);

    // `@abi(.naked)` (naked): params arrive in registers, read directly by the asm
    // body — no frame, no alloca/store (which the LLVM verifier rejects on a
    // naked function). See the sibling guard in the other body-lowering path.
    if (fd.abi != .naked) for (fd.params, 0..) |p, i| {
        const pty = self.resolveParamType(&p);
        // Allocate stack slot for param, store initial value.
        // Refs 0..N-1 are reserved for function parameters by beginFunction.
        const param_ref = Ref.fromIndex(@intCast(i + user_param_base_lf));
        if (self.module.types.isCVariadicCursor(pty)) {
            scope.put(p.name, .{ .ref = self.bindBoundaryCursorParam(param_ref, pty), .ty = pty, .is_alloca = true, .borrowed_cursor = true });
            continue;
        }
        if (pty == .void) {
            self.bindVoidParam(p.name, p.type_expr, param_ref);
            continue;
        }
        const slot = self.builder.alloca(pty);
        self.builder.store(slot, param_ref);
        scope.put(p.name, .{ .ref = slot, .ty = pty, .is_alloca = true });
    };

    // Named multi-return slots as in-scope locals (see the sibling body path).
    const saved_nrn_lf = self.named_return_names;
    const saved_nrd_lf = self.named_return_defaults;
    self.named_return_names = null;
    self.named_return_defaults = null;
    defer {
        self.named_return_names = saved_nrn_lf;
        self.named_return_defaults = saved_nrd_lf;
    }
    if (fd.abi != .naked) self.bindNamedReturnSlots(fd, ret_ty, &scope);

    // Inbound entry points + @abi(.c) sx functions: bind
    // current_ctx_ref to &kDefaultContext. See companion comment
    // in `lowerFunction` for the same case.
    if (fd.abi == .naked) {
        self.current_ctx_ref = Ref.none;
    } else if (!wants_ctx_lf and self.implicit_ctx_enabled) {
        if (self.program_index.lookup(.global, "kDefaultContext")) |dctx_gi| {
            self.current_ctx_ref = self.builder.emit(.{ .global_addr = dctx_gi.id }, self.module.types.ptrTo(.void));
        }
    }
    emitStartBindings(self, fd, name);

    const saved_pcr = self.pending_callable_return;
    const saved_fcr = self.fixed_callable_ret;
    defer {
        self.pending_callable_return = saved_pcr;
        self.fixed_callable_ret = saved_fcr;
    }
    const saved_forming = self.forming_instance;
    defer self.forming_instance = saved_forming;
    self.forming_instance = lower_returns.formingInstance(self, fd);
    var return_binders = installReturnBinder(self, fd, ret_ty);
    defer return_binders.exit();
    if (lower_cpu.enablesForeignArch(self, fd)) self.builder.emitUnreachable() else self.lowerFunctionBody(fd.body, ret_ty, lower_returns.valueAnswersReturn(self, fd));
    if (!self.expansion.awaiting()) self.refuseUntypedReturn(fd, name, ret_ty);

    self.builder.finalize();
    self.localBodyEnded(func_id, name);
}

/// At the top of the entry `main`, a call to each start binding of a module
/// the program holds. A naked `main` is its assembly alone.
fn emitStartBindings(self: *Lowering, fd: *const ast.FnDecl, name: []const u8) void {
    if (fd.abi == .naked or !std.mem.eql(u8, name, "main") or !isExportedEntryFunc(self, fd, name)) return;
    for (runtime_bindings.entries) |b| {
        if (!b.start) continue;
        const fid = self.runtimeBinding(b.name) orelse continue;
        const callee = self.module.getFunction(fid);
        const args: []const Ref = if (callee.has_implicit_ctx) self.alloc.dupe(Ref, &.{self.current_ctx_ref}) catch unreachable else &.{};
        _ = self.builder.emit(.{ .call = .{ .callee = fid, .args = args } }, callee.ret);
    }
}

/// The return-position callable binder `fd`'s body hands back a value for: a
/// `-> $F/(…) -> R` the bindings in force leave unbound. The return routine
/// answers it.
pub fn callableReturnBinder(self: *Lowering, fd: *const ast.FnDecl) ?*const Node {
    const rtn = fd.return_type orelse return null;
    if (Lowering.callableBound(rtn) == null) return null;
    if (self.type_bindings) |bindings| if (bindings.get(rtn.data.type_expr.name)) |ty| if (ty != .unresolved) return null;
    return rtn;
}

/// Check `fd`'s return binder against `ret_ty`, the routine's answer, once,
/// and install a callable binder for its body. The binders the return writes
/// name types in the body until the returned scope exits.
pub fn installReturnBinder(self: *Lowering, fd: *const ast.FnDecl, ret_ty: TypeId) ReturnBinders {
    lower_returns.checkReturnBinderBounds(self, fd, ret_ty);
    const binder = callableReturnBinder(self, fd);
    if (binder) |b| if (ret_ty != .unresolved) self.checkCallableBound(Lowering.callableBound(b).?, b.data.type_expr.name, ret_ty);
    self.pending_callable_return = binder;
    self.fixed_callable_ret = if (binder != null and ret_ty != .unresolved) ret_ty else null;
    return bindReturn(self, fd, ret_ty);
}

/// The bindings a body lowers under once its return is answered.
pub const ReturnBinders = struct {
    scope: ?generics_mod.TypeBindingScope = null,
    saved_decl: ?*const ast.FnDecl = null,
    saved_names: []const []const u8 = &.{},

    pub fn exit(rb: *ReturnBinders) void {
        var scope = rb.scope orelse return;
        var bindings = scope.l.type_bindings.?;
        scope.l.return_binder_decl = rb.saved_decl;
        scope.l.return_binder_names = rb.saved_names;
        scope.exit();
        bindings.deinit();
    }
};

/// Whether `name` is a binder of `fd`'s return that the body being lowered
/// binds from its answer.
pub fn bodyBindsReturnBinder(self: *const Lowering, fd: *const ast.FnDecl, name: []const u8) bool {
    if (self.return_binder_decl != fd) return false;
    for (self.return_binder_names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Each binder `fd`'s return writes bound from `ret_ty`, with the bindings in
/// force: a bare `-> $R` is `ret_ty`, a nested one what matching the return
/// against `ret_ty` binds it to, and the alternatives of a binder's bound add
/// the captures of the one `ret_ty` selects. None when the return writes no
/// binder or `ret_ty` has no type.
fn bindReturn(self: *Lowering, fd: *const ast.FnDecl, ret_ty: TypeId) ReturnBinders {
    if (ret_ty == .unresolved) return .{};
    const rtn = fd.return_type orelse return .{};
    if (!ast.writesBinder(rtn)) return .{};
    var bindings = if (self.type_bindings) |tb| tb.clone() catch @panic("out of memory") else std.StringHashMap(TypeId).init(self.alloc);
    var names = std.ArrayList([]const u8).empty;
    const binders = ReturnBinderWalk{ .l = self, .rtn = rtn, .ret_ty = ret_ty, .bindings = &bindings, .names = &names };
    binders.visit(rtn);
    if (names.items.len == 0) {
        bindings.deinit();
        return .{};
    }
    const saved = ReturnBinders{ .saved_decl = self.return_binder_decl, .saved_names = self.return_binder_names };
    self.return_binder_decl = fd;
    self.return_binder_names = names.toOwnedSlice(self.alloc) catch @panic("out of memory");
    return .{ .scope = generics_mod.installTypeBindings(self, bindings), .saved_decl = saved.saved_decl, .saved_names = saved.saved_names };
}

/// Whether `name` is a binder `fd`'s return writes, in its bounds too.
pub fn returnWritesBinder(fd: *const ast.FnDecl, name: []const u8) bool {
    const rtn = fd.return_type orelse return false;
    const Find = struct {
        name: []const u8,
        pub fn binder(f: @This(), n: []const u8) bool {
            return !std.mem.eql(u8, f.name, n);
        }
    };
    return !ast.eachBinder(rtn, Find{ .name = name });
}

const ReturnBinderWalk = struct {
    l: *Lowering,
    rtn: *const Node,
    ret_ty: TypeId,
    bindings: *std.StringHashMap(TypeId),
    names: *std.ArrayList([]const u8),

    fn visit(w: ReturnBinderWalk, node: *const Node) void {
        switch (node.data) {
            .type_expr => |te| if (te.is_generic) {
                const bound = w.bindings.get(te.name);
                const ty = if (bound != null and bound.? != .unresolved)
                    bound.?
                else if (node == w.rtn)
                    w.ret_ty
                else
                    lower_generic.extractReturnBinder(w.l, w.rtn, w.ret_ty, te.name) orelse return;
                w.bindings.put(te.name, ty) catch @panic("out of memory");
                if (bound == null or bound.? == .unresolved) w.names.append(w.l.alloc, te.name) catch @panic("out of memory");
                for (te.protocol_constraints) |c| if (c.data == .bound_alternatives) {
                    const saved = w.l.type_bindings;
                    w.l.type_bindings = w.bindings.*;
                    defer w.l.type_bindings = saved;
                    var selected = lower_bound.selectAlternative(w.l, c.data.bound_alternatives, ty) orelse continue;
                    defer selected.deinit();
                    var it = selected.iterator();
                    while (it.next()) |e| {
                        if (w.bindings.contains(e.key_ptr.*)) continue;
                        w.bindings.put(e.key_ptr.*, e.value_ptr.*) catch @panic("out of memory");
                        w.names.append(w.l.alloc, e.key_ptr.*) catch @panic("out of memory");
                    }
                };
            },
            .pointer_type_expr => |p| w.visit(p.pointee_type),
            .many_pointer_type_expr => |p| w.visit(p.element_type),
            .slice_type_expr => |p| w.visit(p.element_type),
            .array_type_expr => |p| w.visit(p.element_type),
            .optional_type_expr => |p| w.visit(p.inner_type),
            .parameterized_type_expr => |p| for (p.args) |a| w.visit(a),
            .tuple_type_expr => |p| for (p.field_types) |f| w.visit(f),
            .return_type_expr => |p| for (p.field_types) |f| w.visit(f),
            else => {},
        }
    }
};

// ── Module-const emission ───────────────────────────────────────

/// A numeric constant's value at its type: an integer type takes an integral
/// float, and the folded integer must fit. Null when the type is not numeric
/// or the initializer does not fold.
pub fn numericConstValue(self: *Lowering, ci: ModuleConstInfo, ctx: lower.SourceConstCtx) ?inst_mod.ConstantValue {
    if (ci.value.data == .cast_expr) {
        if (!self.isIntEx(ci.ty) and !isFloat(ci.ty)) return null;
        return self.constCastValue(&ci.value.data.cast_expr, ci.ty, ci.value.span, ctx.frame);
    }
    if (self.isIntEx(ci.ty)) {
        if (program_index_mod.isFloatValuedExpr(ci.value, ctx)) {
            const fv = program_index_mod.evalConstFloatExpr(ci.value, ctx) orelse return null;
            // A refused float still yields a value, so a static reader does not refold the constant as an integer.
            return .{ .int = self.foldIntegralFloat(fv, ci.ty, ci.value.span) orelse 0 };
        }
        switch (program_index_mod.foldCount(ci.value, ctx)) {
            .int => |iv| {
                switch (ci.value.data) {
                    .char_literal => |cl| self.checkCharLiteralFits(cl, ci.ty, ci.value.span),
                    else => self.checkIntLiteralFits(iv, ci.ty, ci.value.span),
                }
                return .{ .int = @truncate(iv) };
            },
            .non_integral, .not_const => {},
        }
    }
    if (isFloat(ci.ty)) {
        if (program_index_mod.evalConstFloatInit(ci.value, ctx, ci.ty)) |value| return .{ .float = value };
    }
    return null;
}

pub fn emitModuleConst(self: *Lowering, name: []const u8, ci: ModuleConstInfo, environment: ?imports.EnvironmentId) Ref {
    if (ci.poisoned) return self.poison(.unresolved);
    const author_pin = self.pinConstValue(ci.value, environment);
    defer author_pin.unpin();
    if (lower.constFoldFrameContains(self.module_const_frame, name, environment)) {
        if (self.diagnostics) |d|
            d.addFmt(.err, ci.value.span, "constant '{s}' depends on itself", .{name});
        return self.builder.constUndef(ci.ty);
    }
    const frame = lower.ConstFoldFrame{ .name = name, .environment = environment, .parent = self.module_const_frame };
    self.module_const_frame = &frame;
    defer self.module_const_frame = frame.parent;
    const errors_before = errorCount(self);
    if (self.numericConstValue(ci, .{ .lowering = self, .frame = &frame })) |value| return switch (value) {
        .int => |iv| self.builder.constInt(iv, ci.ty),
        .float => |fv| self.builder.constFloat(fv, ci.ty),
        else => unreachable,
    };
    if (errorCount(self) != errors_before) return self.builder.constUndef(ci.ty);
    switch (ci.value.data) {
        .int_literal => |lit| {
            // If declared type is float, convert integer value to float constant
            if (ci.ty == .f32 or ci.ty == .f64) {
                return self.builder.constFloat(types.floatFromInt(lit.value, ci.ty), ci.ty);
            }
            return self.builder.constInt(lit.value, ci.ty);
        },
        .char_literal => |lit| {
            if (ci.ty == .f32 or ci.ty == .f64) {
                return self.builder.constFloat(@floatFromInt(lit.value), ci.ty);
            }
            return self.builder.constInt(lit.value, ci.ty);
        },
        .float_literal => |lit| return self.builder.constFloat(lit.value, ci.ty),
        .bool_literal => |lit| return self.builder.emit(.{ .const_bool = lit.value }, .bool),
        .string_literal => |lit| {
            const saved_target = self.target_type;
            defer self.target_type = saved_target;
            self.target_type = if (ci.declared_type) |dt| dt else self.target_type orelse ci.ty;
            const ref = self.lowerStringLiteral(lit);
            if (ci.declared_type) |dt| {
                const ref_ty = self.builder.getRefType(ref);
                if (ref_ty != dt and ref_ty != .void and dt != .unresolved) {
                    return self.coerceToType(ref, ref_ty, dt);
                }
            }
            return ref;
        },
        .undef_literal => return self.builder.constUndef(ci.ty),
        .null_literal => {
            if (self.refuseNullAtNonOptional(ci.ty, ci.value.span)) return self.builder.constUndef(ci.ty);
            return self.nullOf(ci.ty);
        },
        else => {
            // An untyped value takes the use's destination.
            const untyped = ci.declared_type == null and program_index_mod.untypedConst(ci.value, self) != null;
            var demand = self.enterDemand(if (ci.declared_type) |ty| .{ .coerce = ty } else if (untyped) null else .{ .inferred = ci.ty });
            defer demand.restore();
            const saved_static = self.static_literal;
            self.static_literal = true;
            defer self.static_literal = saved_static;
            const ref = self.lowerExpr(ci.value);
            if (ci.declared_type != null) {
                const ref_ty = self.builder.getRefType(ref);
                if (ref_ty != ci.ty and ref_ty != .void and ci.ty != .unresolved and
                    (self.module.types.get(ci.ty) == .optional or self.module.types.get(ci.ty) == .array))
                {
                    return self.coerceToType(ref, ref_ty, ci.ty);
                }
            }
            if (ci.value.data != .call or self.fieldCall(ci.value) != null or self.builder.getRefType(ref) != .void or errorCount(self) != errors_before) return ref;
            if (self.diagnostics) |d|
                d.addFmt(.err, ci.value.span, "'{s}' cannot bind 'void' — this expression produces no value", .{name});
            return self.poison(.unresolved);
        },
    }
}
