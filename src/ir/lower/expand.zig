//! Module-scope declaration expansion: `inline if`, `inline match`, and
//! `inline for`.
//!
//! Import resolution leaves these drivers OPAQUE — a branch's declarations,
//! including the modules a branch-local `@import` names, stay inside the node.
//! Lowering owns the evaluation: a driver is folded here against the same
//! comptime facts an in-function `inline if` folds against, and only the
//! selected group is SPLICED into module scope, at the driver's own place in
//! declaration order.
//!
//! Containment is what the opacity buys: the windows and posix `std.fs`
//! backends both resolve, both author `fsFileIsValid`, and neither reaches
//! module scope until its branch is selected.
//!
//! A condition or iterable that COMPUTES rather than names is executed, not
//! folded: the `@run` it reaches runs on the one comptime VM, against the
//! decided declaration space and the settled program Context. Both are
//! scheduled facts of the same worklist every other threshold read uses, so a
//! run that cannot start yet parks its driver, and a run that suspends
//! mid-flight keeps its VM until the fact it awaits fires.
//!
//! The pre-lowering facts are already built by the time a group is selected, so
//! the splice MINTS them: module scope entry, import graph edge, raw decl fact,
//! `DeclId`, source and visibility provenance. Everything after that is the
//! ordinary treatment of a textual declaration — the scan registers the group
//! in its own place, so a name a group declares is a declaration like any other.

const std = @import("std");
const ast = @import("../../ast.zig");
const Node = ast.Node;
const imports = @import("../../imports.zig");
const types = @import("../types.zig");
const TypeId = types.TypeId;
const comptime_vm = @import("../comptime_vm.zig");
const comptime_value = @import("../comptime_value.zig");

const lower = @import("../lower.zig");
const lower_open_set = @import("open_set.zig");
const lower_decl = @import("decl.zig");
const Lowering = lower.Lowering;

/// Expand every module-scope driver the program declares, returning the
/// expanded root declaration list. Runs before the scan: a group's
/// declarations are its module's declarations, so they must register in their
/// own textual place, among the text they were written among.
pub fn expandModuleDrivers(self: *Lowering, decls: []const *Node) []const *Node {
    var ex = Expansion{
        .self = self,
        .scope = decls,
        .expanded = std.AutoHashMap(*const Node, void).init(self.alloc),
        .raised = std.AutoHashMap(*const Node, void).init(self.alloc),
        .lists = std.AutoHashMap(ListKey, *Expanded).init(self.alloc),
        .primed = .init(self.alloc),
        .spliced = std.ArrayList(*Node).empty,
        .parked = std.ArrayList(ParkedDriver).empty,
        .ledgers = std.ArrayList(*Ledger).empty,
        .cursors = std.ArrayList(*std.StringHashMap([]const u8)).empty,
        .runs = std.AutoHashMap(*const Node, RunResult).init(self.alloc),
        .for_bodies = .init(self.alloc),
        .namespaces = .init(self.alloc),
    };
    defer ex.deinit();

    ex.primeTargetFacts(decls);
    // Every driver registers — with the declarations its unexpanded branches
    // could still make — BEFORE any of them folds. A question asked while the
    // first driver folds must already know what the last one might contribute.
    ex.registerDrivers(decls);
    var expanded: []const *Node = decls;
    ex.expandListInto(decls, .transitive, .{ .slot = &expanded });
    ex.expandNamespaces(expanded);
    // A driver that could not decide is parked, not decided: run the drain to
    // quiescence, then write every list from its now-complete slots.
    _ = ex.applyDeferredBindings();
    ex.drainParked();
    ex.flushLists();
    self.expansion.reportDeadlock(self.diagnostics);
    // The member surface publishes last, per module, and only where no driver
    // that could still declare into that scope remains.
    ex.publishNamespaceMembers();
    lower_decl.settleSpeculativeSignatures(self);
    return expanded;
}

/// Which view of a module a declaration list is: `own` carries only what the
/// module itself authored (a namespace's member surface), `transitive` also
/// carries what its flat imports merged in.
const ListKind = enum { own, transitive };

const ListKey = struct { ptr: usize, len: usize, kind: ListKind };

/// One expanded declaration list, held as SLOTS rather than a finished slice:
/// every driver owns its own slot, so a driver that parks still lands its
/// group at its own place in declaration order once the fact it awaits fires.
const Expanded = struct {
    chunks: std.ArrayList(Chunk),
    sinks: std.ArrayList(Sink),
};

const Chunk = union(enum) {
    node: *Node,
    /// A driver's slot, filled when the driver folds — which may be after the
    /// pass that reached it.
    group: *std.ArrayList(*Node),
};

/// Where an expanded list is written back. A namespace target lives in a map
/// lowering can still grow, so it is addressed by its keys instead of by a
/// pointer a later insertion could move.
const Sink = union(enum) {
    slot: *[]const *Node,
    ns_target: struct { importer: imports.EnvironmentId, alias: []const u8 },
};

/// The dedup state one declaration list is merged against. It outlives the
/// pass: a driver that parks merges its group against the same ledger when it
/// resumes.
const Ledger = struct {
    kind: ListKind,
    names: std.StringHashMap(void),
    nodes: std.AutoHashMap(*const Node, void),
};

/// What driving a `@run` produced. A body-bearing run is EXECUTED, once: the
/// value it settled on is kept for every re-fold that reaches it, and an
/// evaluation that suspended keeps its VM — heap, task, VM-local Context — so
/// the resume lands at the instruction that asked rather than restarting the
/// run.
const RunResult = union(enum) {
    value: comptime_value.Value,
    parked: *comptime_vm.Evaluation,
    /// Ran and produced nothing a condition can read — the ordinary
    /// unevaluable-condition path takes it from here.
    unevaluable,
};

/// A driver suspended mid-fold: everything its resumption needs, plus the
/// fact it is waiting on, rendered for the deadlock diagnostic.
const ParkedDriver = struct {
    decl: *const Node,
    src: ?[]const u8,
    group: Group,
    declared: ?*std.StringHashMap([]const u8),
    cursor: []const u8,
    awaited: []const u8,
};

const DeferredBinding = struct {
    scope: *Node,
    name: []const u8,
    replacement: *const Node,
};

/// A spliced named import and the importer-side key of its namespace target.
const SplicedNamespace = struct {
    node: *Node,
    importer: imports.EnvironmentId,
    alias: []const u8,
};

const Expansion = struct {
    self: *Lowering,
    /// The root declaration list — where an `inline for` looks up the curated
    /// type list its iterable names.
    scope: []const *Node,
    /// Drivers already registered. One driver node is reachable from several
    /// views of its module; its declarations are minted exactly once.
    expanded: std.AutoHashMap(*const Node, void),
    raised: std.AutoHashMap(*const Node, void),
    /// Expanded declaration lists, keyed by the input slice: the module views
    /// share slices, and one expansion answers all of them.
    lists: std.AutoHashMap(ListKey, *Expanded),
    /// Names a driver's condition already pulled into registration. Priming a
    /// name is a write to the real declaration facts, so it happens once.
    primed: std.AutoHashMap(imports.DeclId, void),
    /// Everything a taken group has put into module scope. Together with the
    /// textual root list this IS the decided declaration space — what a
    /// question asked by a later driver is answered against.
    spliced: std.ArrayList(*Node),
    /// Drivers whose condition asked a question no set can answer yet.
    parked: std.ArrayList(ParkedDriver),
    ledgers: std.ArrayList(*Ledger),
    cursors: std.ArrayList(*std.StringHashMap([]const u8)),
    /// Every `@run` a driver condition reached, by node — the run is evaluated
    /// once and read as often as the folds that reach it need.
    runs: std.AutoHashMap(*const Node, RunResult),
    /// Whether the fold being driven parked on a fact it could not answer.
    just_parked: bool = false,
    parked_any: bool = false,
    deferred_bindings: std.ArrayList(DeferredBinding) = .empty,
    for_bodies: std.AutoHashMap(*const Node, []const *Node),
    /// Namespace nodes whose views are expanded.
    namespaces: std.AutoHashMap(*const Node, void),
    /// Named imports taken groups spliced. A parked driver's group splices
    /// after `expandNamespaces` has run, so the drain expands their views.
    spliced_namespaces: std.ArrayList(SplicedNamespace) = .empty,
    /// The scopes whose lists are being expanded, outermost first. A flat
    /// import inside one can bring them back through the file that holds
    /// them; every ledger made meanwhile counts them as present, so none is
    /// merged into its own list.
    scope_walk: std.ArrayList(*const Node) = .empty,

    fn deinit(ex: *Expansion) void {
        ex.expanded.deinit();
        ex.raised.deinit();
        ex.lists.deinit();
        ex.primed.deinit();
        ex.spliced.deinit(ex.self.alloc);
        ex.parked.deinit(ex.self.alloc);
        for (ex.ledgers.items) |l| {
            l.names.deinit();
            l.nodes.deinit();
        }
        ex.ledgers.deinit(ex.self.alloc);
        for (ex.cursors.items) |c| c.deinit();
        ex.cursors.deinit(ex.self.alloc);
        var runs = ex.runs.valueIterator();
        while (runs.next()) |r| {
            if (r.* == .parked) r.*.parked.destroy();
        }
        ex.runs.deinit();
        ex.deferred_bindings.deinit(ex.self.alloc);
        ex.for_bodies.deinit();
        ex.namespaces.deinit();
        ex.spliced_namespaces.deinit(ex.self.alloc);
        ex.scope_walk.deinit(ex.self.alloc);
    }

    fn decided(ex: *Expansion, decl: *Node) void {
        ex.spliced.append(ex.self.alloc, decl) catch {};
    }

    /// Register every driver the program's declaration lists hold, so the
    /// contribution ledger is complete before the first fold. A driver reached
    /// only through a branch-local `@import` registers when that branch is
    /// selected; otherwise its contributions are covered by the driver whose
    /// body holds the import.
    fn registerDrivers(ex: *Expansion, decls: []const *Node) void {
        var seen = std.AutoHashMap(*const Node, void).init(ex.self.alloc);
        defer seen.deinit();
        ex.registerDriversIn(decls, &seen);
    }

    fn registerDriversIn(ex: *Expansion, decls: []const *Node, seen: *std.AutoHashMap(*const Node, void)) void {
        for (decls) |decl| {
            const saved = ex.self.lexicalContext();
            defer ex.self.restoreLexicalContext(saved);
            ex.self.setDeclarationContext(decl);
            if (imports.isModuleDriver(decl)) {
                ex.self.expansion.registerDriver(decl, ex.self.current_environment, ex.self.program_index.declarations(), ex.self.program_index.module_cache);
                continue;
            }
            if (decl.data == .scope_decl) {
                ex.registerDriversIn(decl.data.scope_decl.decls, seen);
                continue;
            }
            if (decl.data != .namespace_decl) continue;
            if (seen.contains(decl)) continue;
            seen.put(decl, {}) catch {};
            const ns = &decl.data.namespace_decl;
            const target = if (ex.self.current_environment) |env|
                ex.self.program_index.declarations().environment(env).namespaces.get(ns.name)
            else
                null;
            ex.self.setCurrentEnvironment(if (target) |t| t.environment else null);
            ex.registerDriversIn(ns.own_decls, seen);
            ex.registerDriversIn(ns.decls, seen);
        }
    }

    /// The comptime facts a driver folds against, established before the scan
    /// that would otherwise establish them: the two target enums `@host`'s os
    /// and arch fields are tags of, and the module constants a condition can
    /// name.
    fn primeTargetFacts(ex: *Expansion, decls: []const *Node) void {
        const context = ex.self.lexicalContext();
        defer ex.self.restoreLexicalContext(context);
        ex.self.injectComptimeConstants();
        const authored = ast.scopeDeclarations(ex.self.alloc, decls) catch @panic("out of memory");
        ex.self.registerLiteralModuleConsts(authored);
        ex.self.registerConstAliases(authored);
    }

    /// Expand every namespaced module's views in place, so a driver written in
    /// a module reachable only through an alias expands too, and its group is
    /// part of that module's member surface.
    fn expandNamespaces(ex: *Expansion, decls: []const *Node) void {
        ex.expandNamespaceNodes(decls, &ex.namespaces);

        // Expanding a target mints declaration facts, which can grow the edge
        // map itself — so the aliases are collected before any of them folds.
        const table = ex.self.program_index.decl_table orelse return;
        var targets = std.ArrayList(Sink).empty;
        defer targets.deinit(ex.self.alloc);
        for (table.environments.items, 0..) |env, i| {
            var aliases = env.namespaces.keyIterator();
            while (aliases.next()) |alias| {
                targets.append(ex.self.alloc, .{ .ns_target = .{ .importer = @enumFromInt(@as(u32, @intCast(i))), .alias = alias.* } }) catch @panic("out of memory");
            }
        }
        for (targets.items) |sink| {
            const list = ex.namespaceTargetList(sink.ns_target.importer, sink.ns_target.alias) orelse continue;
            ex.expandListInto(list, .own, sink);
        }
    }

    /// Expand, in splice order, the views of every named import spliced since
    /// the last call, returning whether one of them was not yet expanded.
    fn expandSplicedNamespaces(ex: *Expansion) bool {
        var fresh = false;
        var i: usize = 0;
        while (i < ex.spliced_namespaces.items.len) : (i += 1) {
            const ns = ex.spliced_namespaces.items[i];
            if (!ex.namespaces.contains(ns.node)) fresh = true;
            ex.expandNamespaceNodes(&[_]*Node{ns.node}, &ex.namespaces);
            const list = ex.namespaceTargetList(ns.importer, ns.alias) orelse continue;
            ex.expandListInto(list, .own, .{ .ns_target = .{ .importer = ns.importer, .alias = ns.alias } });
        }
        ex.spliced_namespaces.clearRetainingCapacity();
        return fresh;
    }

    fn namespaceTargetList(ex: *Expansion, importer: imports.EnvironmentId, alias: []const u8) ?[]const *Node {
        const table = ex.self.program_index.decl_table orelse return null;
        const target = table.environment(importer).namespaces.get(alias) orelse return null;
        return target.own_decls;
    }

    fn publishNamespaceMembers(ex: *Expansion) void {
        const table = ex.self.program_index.decl_table orelse return;
        var i: usize = 0;
        while (i < table.environments.items.len) : (i += 1) {
            const env: imports.EnvironmentId = @enumFromInt(@as(u32, @intCast(i)));
            var aliases = table.environment(env).namespaces.valueIterator();
            while (aliases.next()) |target| {
                if (!ex.self.expansion.environmentFinal(target.environment)) continue;
                const ids = table.memberIds(target.environment, target.own_decls) catch @panic("out of memory");
                target.member_ids = ids;
            }
        }
    }

    fn expandNamespaceNodes(ex: *Expansion, list: []const *Node, seen: *std.AutoHashMap(*const Node, void)) void {
        for (list) |decl| {
            if (decl.data == .scope_decl) {
                ex.scope_walk.append(ex.self.alloc, decl) catch @panic("out of memory");
                defer _ = ex.scope_walk.pop();
                const scope = &decl.data.scope_decl;
                ex.expandListInto(scope.decls, .transitive, .{ .slot = &scope.decls });
                ex.expandNamespaceNodes(scope.decls, seen);
                continue;
            }
            if (decl.data != .namespace_decl) continue;
            if (seen.contains(decl)) continue;
            seen.put(decl, {}) catch {};
            const ns = &decl.data.namespace_decl;
            ex.expandListInto(ns.own_decls, .own, .{ .slot = &ns.own_decls });
            ex.expandListInto(ns.decls, .transitive, .{ .slot = &ns.decls });
            ex.expandNamespaceNodes(ns.decls, seen);
        }
    }

    /// Expand one declaration list — every driver replaced by its selected
    /// group — and write the result to `sink`. A list with nothing to expand
    /// leaves the sink alone; a list already expanded answers from the cache,
    /// since the module views share slices.
    fn expandListInto(ex: *Expansion, list: []const *Node, kind: ListKind, sink: Sink) void {
        if (list.len == 0) return;
        var expandable = false;
        for (list) |decl| {
            if (imports.isModuleDriver(decl) or decl.data == .error_directive) {
                expandable = true;
                break;
            }
        }
        if (!expandable) return;

        const key = ListKey{ .ptr = @intFromPtr(list.ptr), .len = list.len, .kind = kind };
        if (ex.lists.get(key)) |cached| {
            cached.sinks.append(ex.self.alloc, sink) catch {};
            ex.writeSink(sink, ex.flatten(cached));
            return;
        }

        const exp = ex.self.alloc.create(Expanded) catch return;
        exp.* = .{ .chunks = .empty, .sinks = .empty };
        exp.sinks.append(ex.self.alloc, sink) catch {};
        ex.lists.put(key, exp) catch {};

        const ledger = ex.self.alloc.create(Ledger) catch return;
        ledger.* = .{
            .kind = kind,
            .names = std.StringHashMap(void).init(ex.self.alloc),
            .nodes = std.AutoHashMap(*const Node, void).init(ex.self.alloc),
        };
        ex.ledgers.append(ex.self.alloc, ledger) catch {};
        for (ex.scope_walk.items) |scope| ledger.nodes.put(scope, {}) catch {};
        for (list) |decl| {
            ledger.nodes.put(decl, {}) catch {};
            if (decl.data.declName()) |name| ledger.names.put(name, {}) catch {};
        }

        for (list) |decl| {
            if (imports.isModuleDriver(decl)) {
                const slot = ex.self.alloc.create(std.ArrayList(*Node)) catch return;
                slot.* = .empty;
                exp.chunks.append(ex.self.alloc, .{ .group = slot }) catch {};
                var group = Group{ .ex = ex, .out = slot, .ledger = ledger };
                _ = group.expandDriver(decl, decl.source_file, null, "");
                continue;
            }
            if (decl.data == .error_directive) {
                ex.raise(decl);
                continue;
            }
            exp.chunks.append(ex.self.alloc, .{ .node = decl }) catch {};
        }
        ex.writeSink(sink, ex.flatten(exp));
    }

    fn flatten(ex: *Expansion, exp: *Expanded) []const *Node {
        var out = std.ArrayList(*Node).empty;
        for (exp.chunks.items) |chunk| switch (chunk) {
            .node => |n| out.append(ex.self.alloc, n) catch {},
            .group => |g| out.appendSlice(ex.self.alloc, g.items) catch {},
        };
        return out.toOwnedSlice(ex.self.alloc) catch &.{};
    }

    fn writeSink(ex: *Expansion, sink: Sink, list: []const *Node) void {
        switch (sink) {
            .slot => |p| p.* = list,
            .ns_target => |t| {
                const table = ex.self.program_index.decl_table orelse return;
                const target = table.environment(t.importer).namespaces.get(t.alias).?;
                const ids = table.memberIds(target.environment, list) catch @panic("out of memory");
                const updated = table.environment(t.importer).namespaces.getPtr(t.alias).?;
                updated.own_decls = list;
                updated.member_ids = ids;
            },
        }
    }

    /// Every list, rewritten from its slots after the drain. Only a driver
    /// that parked can have left a slot empty past its pass.
    fn flushLists(ex: *Expansion) void {
        if (!ex.parked_any) return;
        var it = ex.lists.valueIterator();
        while (it.next()) |exp| {
            const list = ex.flatten(exp.*);
            for (exp.*.sinks.items) |sink| ex.writeSink(sink, list);
        }
    }

    fn applyDeferredBindings(ex: *Expansion) bool {
        var changed = false;
        var i: usize = 0;
        while (i < ex.deferred_bindings.items.len) {
            const binding = ex.deferred_bindings.items[i];
            const selected = Group.scopeCursorBinding(ex, binding.scope, binding.name);
            if (selected == .pending) {
                i += 1;
                continue;
            }
            if (selected == .cursor) {
                var subst = ast.Substitution.init(ex.self.alloc);
                defer subst.deinit();
                subst.scope_shadow = .{ .context = ex, .select = Group.scopeCursorBinding, .defer_binding = Group.deferScopeBinding };
                subst.author_source = binding.scope.source_file;
                subst.put(binding.name, binding.replacement) catch @panic("out of memory");
                ast.substituteCursor(binding.scope, &subst);
            }
            _ = ex.deferred_bindings.swapRemove(i);
            changed = true;
        }
        return changed;
    }

    /// Fold every parked driver whose awaited fact has fired, to quiescence.
    /// Resuming one retires it, which can close the set the next is waiting
    /// on — so the loop runs until nothing moves. Whatever is left is handed
    /// to the worklist, which refuses it as the expansion deadlock.
    fn drainParked(ex: *Expansion) void {
        var progress = true;
        while (progress) {
            progress = ex.applyDeferredBindings();
            progress = ex.advanceRuns() or progress;
            var i: usize = 0;
            while (i < ex.parked.items.len) {
                var p = ex.parked.items[i];
                ex.self.expansion.awaited = null;
                ex.just_parked = false;
                _ = p.group.expandDriverBody(p.decl, p.src, p.declared, p.cursor);
                if (ex.just_parked) {
                    ex.just_parked = false;
                    ex.parked.items[i].awaited = ex.self.expansion.awaited orelse p.awaited;
                    i += 1;
                    continue;
                }
                ex.self.expansion.retire(p.decl);
                _ = ex.parked.orderedRemove(i);
                progress = true;
            }
            progress = ex.expandSplicedNamespaces() or progress;
        }
        // The diagnostic is about the driver, not about how many views of its
        // module reached it.
        var named = std.AutoHashMap(*const Node, void).init(ex.self.alloc);
        defer named.deinit();
        for (ex.parked.items) |p| {
            if (named.contains(p.decl)) continue;
            named.put(p.decl, {}) catch {};
            ex.self.expansion.parkDriver(driverWhat(p.decl), p.awaited, driverSpan(p.decl), p.src);
        }
    }

    fn parkDriver(ex: *Expansion, group: Group, decl: *const Node, src: ?[]const u8, declared: ?*std.StringHashMap([]const u8), cursor: []const u8) void {
        // One driver node is reachable from several views of its module, and
        // each view holds its own slot — so each waits on its own bookmark.
        for (ex.parked.items) |p| {
            if (p.decl == decl and p.group.out == group.out) return;
        }
        ex.parked_any = true;
        ex.parked.append(ex.self.alloc, .{
            .decl = decl,
            .src = src,
            .group = group,
            .declared = declared,
            .cursor = cursor,
            .awaited = ex.self.expansion.awaited orelse "",
        }) catch {};
    }

    /// The ground a comptime evaluation stands on, as a scheduled fact.
    ///
    /// An evaluation reads the DECIDED declaration space — what the program
    /// wrote plus what taken groups have spliced — and, where the program has
    /// one, the implicit Context. The Context is a single program-global
    /// layout, so it cannot be read before it is settled: while any undecided
    /// driver could still write a `@context.extend` or a `Context`, the fact
    /// is not publishable and the asking driver parks against it exactly as it
    /// parks against an open set whose layout is not final. Once nothing can
    /// contribute, the decided space settles whether the program has a Context
    /// and registers (incrementally — a declaration is scanned once), the
    /// Context layout assembles, and the exact `kDefaultContext` is emitted. A
    /// field type a taken group has not declared yet is the same wait: another
    /// driver's group can still supply it.
    fn contextReady(ex: *Expansion) bool {
        const self = ex.self;
        if (!self.expansion.contextFinal()) {
            ex.awaitContext();
            return false;
        }
        ex.registerDecided();
        if (!self.implicit_ctx_enabled) return true;
        if (!self.assembleContextIfReady()) {
            ex.awaitContext();
            return false;
        }
        self.emitDefaultContextGlobalEarly();
        if (!self.program_index.contains(.global, "kDefaultContext")) {
            ex.awaitContext();
            return false;
        }
        return true;
    }

    fn awaitContext(ex: *Expansion) void {
        ex.self.awaitFact("the program Context to be final");
    }

    /// Register the decided declaration space the way `lowerRoot` registers the
    /// whole program: the Context mode, the `@context.extend` collection, then
    /// the scan. The scan is incremental — a declaration is registered once,
    /// whichever pass reached it first — so a group spliced since the last
    /// evaluation is all that is added, and the whole-program pass later adds
    /// only what expansion never registered. The scan therefore reports its
    /// declarations' errors; the collection is quiet, since the whole-program
    /// pass collects and validates every extension again. A namespaced list
    /// stays open to later scans, which register what this one left to them.
    fn registerDecided(ex: *Expansion) void {
        const self = ex.self;
        const space = ex.decidedList();
        self.adoptContextMode(space);
        const saved_src = self.lexicalContext();
        self.incremental_scan = true;
        defer self.restoreLexicalContext(saved_src);
        const mute = Lowering.Mute.enter(self);
        self.collectContextExtensions(space);
        mute.restore();
        self.scanDecls(space);
        self.scanned_namespaces.entered.clearRetainingCapacity();
    }

    fn decidedList(ex: *Expansion) []const *const Node {
        var out = std.ArrayList(*const Node).empty;
        for (ex.scope) |decl| out.append(ex.self.alloc, decl) catch {};
        for (ex.spliced.items) |decl| out.append(ex.self.alloc, decl) catch {};
        return ast.scopeDeclarations(ex.self.alloc, out.items) catch @panic("out of memory");
    }

    /// Execute the `@run` a driver condition reached. The wrapper lowers under
    /// the same fold that reached it, so a threshold read inside the body parks
    /// the driver before the VM starts; from there the evaluation OWNS its VM,
    /// and a fact it awaits mid-flight keeps the whole continuation.
    fn driveRun(ex: *Expansion, node: *const Node, expr: *const Node, src: ?[]const u8) ?bool {
        const value = ex.runValue(node, expr, src, .bool) orelse return null;
        return switch (value) {
            .boolean => |b| b,
            else => null,
        };
    }

    fn runValue(ex: *Expansion, node: *const Node, expr: *const Node, src: ?[]const u8, ret_ty: TypeId) ?comptime_value.Value {
        const self = ex.self;
        if (ex.runs.get(node)) |result| switch (result) {
            .value => |v| return v,
            .unevaluable => return null,
            .parked => |e| {
                self.awaitFact(lower_open_set.describeFact(self, e.state.parked));
                return null;
            },
        };
        if (!ex.contextReady()) return null;

        const saved_src = self.lexicalContext();
        defer self.restoreLexicalContext(saved_src);
        self.setCurrentSourceFile(src);
        const func_id = self.createComptimeFunction("__drive", .expansion, expr, ret_ty);
        // A read the body reached that no set can answer yet is the DRIVER's
        // wait: the run has not begun, so nothing is suspended and nothing is
        // recorded — the fold that resumes lowers the wrapper again.
        if (self.expansion.awaited != null) return null;

        const evaluation = comptime_vm.tryEval(self.alloc, self.module, func_id, null, null, self.factScheduler(), self.allowedRecovery());
        if (evaluation.state == .parked) {
            ex.runs.put(node, .{ .parked = evaluation }) catch {};
            self.awaitFact(lower_open_set.describeFact(self, evaluation.state.parked));
            return null;
        }
        return ex.settleRun(node, evaluation);
    }

    /// Record a finished evaluation's result and release its VM.
    fn settleRun(ex: *Expansion, node: *const Node, evaluation: *comptime_vm.Evaluation) ?comptime_value.Value {
        const value = evaluation.completed();
        evaluation.destroy();
        ex.runs.put(node, if (value) |v| .{ .value = v } else .unevaluable) catch {};
        return value;
    }

    /// Hand every suspended run the fact it awaits, where the drain has made
    /// one answerable. The evaluation resumes AT the instruction that asked —
    /// its frames below are the ones that parked — so a run executes exactly
    /// once however many facts it waited on.
    fn advanceRuns(ex: *Expansion) bool {
        var progress = false;
        var it = ex.runs.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .parked) continue;
            const evaluation = entry.value_ptr.*.parked;
            const scheduler = ex.self.factScheduler();
            switch (scheduler.resolve(scheduler.ctx, evaluation.state.parked)) {
                .later => continue,
                .now => |resolution| {
                    evaluation.resumeWith(resolution);
                    progress = true;
                    if (evaluation.state == .parked) continue;
                    _ = ex.settleRun(entry.key_ptr.*, evaluation);
                },
            }
        }
        return progress;
    }

    /// Fold one driver's operand under the scheduling discipline: every
    /// non-monotone read it reaches — a membership question, an impl-visibility
    /// question, a name lookup — may WAIT here, because this fold is the one
    /// thing the drain can run again once the fact fires.
    fn fold(ex: *Expansion, comptime T: type, comptime drive: fn (*Expansion, *const Node, ?[]const u8, u8) ?T, node: *const Node, src: ?[]const u8) ?T {
        const context = ex.self.lexicalContext();
        defer ex.self.restoreLexicalContext(context);
        ex.self.expansion.awaited = null;
        const saved = ex.self.expansion.folding;
        ex.self.expansion.folding = true;
        defer ex.self.expansion.folding = saved;
        const mark = ex.self.foldMark();
        defer ex.self.endFoldAttempt(mark, saved);
        return drive(ex, node, src, 0);
    }

    /// The sole evaluator of a module-scope driver condition. It folds the
    /// facts the scan primed (targets, module constants) and, where the
    /// condition asks about the program instead, drives what the answer needs:
    /// the `@run` a named constant binds, the declarations a membership
    /// question names. Whichever route answers, the driver is the worklist's.
    fn driveCondition(ex: *Expansion, node: *const Node, src: ?[]const u8, depth: u8) ?bool {
        if (depth > 16) return null;
        switch (node.data) {
            .unary_op => |uo| {
                if (uo.op != .not) return null;
                const inner = ex.driveCondition(uo.operand, src, depth + 1) orelse return null;
                return !inner;
            },
            .binary_op => |bo| {
                if (bo.op == .and_op) {
                    const lhs = ex.driveCondition(bo.lhs, src, depth + 1) orelse return null;
                    if (!lhs) return false;
                    return ex.driveCondition(bo.rhs, src, depth + 1);
                }
                if (bo.op == .or_op) {
                    const lhs = ex.driveCondition(bo.lhs, src, depth + 1) orelse return null;
                    if (lhs) return true;
                    return ex.driveCondition(bo.rhs, src, depth + 1);
                }
                // A conformance or category question is the driver's own fact:
                // its answer parks against the impl set exactly as a body-level
                // one does, so it is asked here rather than through the value
                // fold, which answers only `==`.
                if (bo.op == .is_op) return ex.driveIsCondition(bo.lhs, bo.rhs, src);
                if (bo.op != .eq and bo.op != .neq) return null;
                const lhs = ex.driveValue(bo.lhs, src, depth + 1) orelse return null;
                return ex.self.compareComptimeValue(lhs, &bo);
            },
            .identifier => |id| {
                if (ex.self.evalComptimeCondition(node)) |folded| return folded;
                const cd = constNamed(ex, id.name, src) orelse {
                    _ = ex.self.bareNameMissWaits(id.name);
                    return null;
                };
                const saved = ex.self.lexicalContext();
                defer ex.self.restoreLexicalContext(saved);
                ex.self.setDeclarationContext(cd);
                return ex.driveCondition(cd.data.const_decl.value, cd.source_file, depth + 1);
            },
            // A comptime STRUCT root is a value, not a namespace: the field
            // projects here, and a miss is unfoldable rather than a name the
            // driver waits on.
            .field_access => |fa| {
                const on_struct = if (ex.self.evalComptimeValue(fa.object)) |root| root == .struct_val else false;
                if (!on_struct) return ex.driveQualified(bool, driveCondition, node, src, depth);
                const v = ex.self.evalComptimeValue(node) orelse return null;
                return if (v == .bool_val) v.bool_val else null;
            },
            .comptime_expr => |ce| {
                if (!ex.self.expansion.claimRun(node)) return null;
                defer ex.self.expansion.releaseRun(node);
                if (ex.driveCondition(ce.expr, src, depth + 1)) |folded| return folded;
                // The run computes rather than names: it EXECUTES, under this
                // fold, on the one comptime VM.
                if (ex.self.expansion.awaited != null) return null;
                return ex.driveRun(node, ce.expr, src);
            },
            .call => return null,
            else => return ex.self.evalComptimeCondition(node),
        }
    }

    /// A module-scope driver operand as the value an `inline match` arm or an
    /// `==` tests, read through the routes a condition takes.
    fn driveValue(ex: *Expansion, node: *const Node, src: ?[]const u8, depth: u8) ?Lowering.ComptimeValue {
        if (depth > 16) return null;
        if (ex.self.evalComptimeValue(node)) |v| return v;
        switch (node.data) {
            .int_literal => |il| return .{ .int_val = il.value },
            .char_literal => |cl| return .{ .int_val = cl.value },
            .bool_literal => |bl| return .{ .bool_val = bl.value },
            .identifier => |id| {
                const cd = constNamed(ex, id.name, src) orelse {
                    _ = ex.self.bareNameMissWaits(id.name);
                    return null;
                };
                const saved = ex.self.lexicalContext();
                defer ex.self.restoreLexicalContext(saved);
                ex.self.setDeclarationContext(cd);
                const decl = cd.data.const_decl;
                if (decl.type_annotation) |annotation| if (decl.value.data == .enum_literal) {
                    const enum_name = ast.bareName(annotation) orelse return null;
                    return ex.enumTag(enum_name, decl.value.data.enum_literal.name) orelse {
                        _ = ex.self.bareNameMissWaits(enum_name);
                        return null;
                    };
                };
                return ex.driveValue(decl.value, cd.source_file, depth + 1);
            },
            .field_access => |fa| {
                if (ex.self.evalComptimeValue(fa.object)) |root| if (root == .struct_val) return null;
                if (ex.self.qualifiedTypeName(fa.object)) |enum_name| {
                    defer ex.self.alloc.free(enum_name);
                    if (ex.enumTag(enum_name, fa.field)) |tag| return tag;
                }
                return ex.driveQualified(Lowering.ComptimeValue, driveValue, node, src, depth);
            },
            .comptime_expr => |ce| {
                if (!ex.self.expansion.claimRun(node)) return null;
                defer ex.self.expansion.releaseRun(node);
                if (ex.driveValue(ce.expr, src, depth + 1)) |v| return v;
                if (ex.self.expansion.awaited != null) return null;
                return switch (ex.runValue(node, ce.expr, src, ex.self.inferExprType(ce.expr)) orelse return null) {
                    .int => |i| .{ .int_val = i },
                    .boolean => |b| .{ .bool_val = b },
                    else => null,
                };
            },
            else => return null,
        }
    }

    /// The tag `variant` names in the enum `enum_name` denotes, which is
    /// registered for the read. Null when the name selects no enum, or the enum
    /// no payloadless `variant`.
    fn enumTag(ex: *Expansion, enum_name: []const u8, variant: []const u8) ?Lowering.ComptimeValue {
        const id = ex.declarationNamed(enum_name) orelse return null;
        const decl = ex.self.program_index.declaration(id).node.?;
        const ed: *const ast.EnumDecl = switch (decl.data) {
            .enum_decl => |*ed| ed,
            .const_decl => |cd| if (cd.value.data == .enum_decl) &cd.value.data.enum_decl else return null,
            else => return null,
        };
        ex.primeDecl(enum_name);
        const ty = ex.self.module.types.type_decl_tids.get(@ptrCast(ed)) orelse return null;
        if (!ex.self.isPayloadlessVariant(ty, variant)) return null;
        const tag = ex.self.findVariantIndex(ex.self.module.types.get(ty).@"enum".variants, variant).?;
        return .{ .enum_tag = .{ .ty = ty, .tag = tag } };
    }

    /// A namespace-qualified constant as a driver operand. A HIT is readable
    /// the moment it exists — declarations are never removed — so it folds
    /// straight through the member's own value. A MISS is the non-monotone
    /// half: the named module may still be expanding, so the fold waits for
    /// that exact scope to stop growing rather than reading an absence
    /// (§7.9).
    fn driveQualified(ex: *Expansion, comptime T: type, comptime drive: fn (*Expansion, *const Node, ?[]const u8, u8) ?T, node: *const Node, src: ?[]const u8, depth: u8) ?T {
        const path = ex.self.qualifiedTypeName(node) orelse return null;
        defer ex.self.alloc.free(path);
        const from = src orelse ex.self.main_file orelse return null;
        switch (ex.self.qualifiedMemberVerdictFrom(path, from)) {
            .selected => |sel| {
                const decl = ex.self.program_index.declaration(sel.author.id).node.?;
                if (decl.data != .const_decl) return null;
                const saved = ex.self.lexicalContext();
                defer ex.self.restoreLexicalContext(saved);
                ex.self.setAuthorContext(sel.author.id);
                return drive(ex, decl.data.const_decl.value, sel.author.source, depth + 1);
            },
            .missing => |m| {
                _ = ex.self.namespaceMissWaits(m);
                return null;
            },
            .not_qualified => {
                const head = path[0 .. std.mem.indexOfScalar(u8, path, '.') orelse path.len];
                _ = ex.self.bareNameMissWaits(head);
                return null;
            },
            .ambiguous => return null,
        }
    }

    /// `T is <target>` as a driver condition. The question is answerable only
    /// against real declarations, so the names it spells are registered first;
    /// the answer itself comes from the one canonical source for the kind, and
    /// waits on whatever an undecided driver could still change about it.
    fn driveIsCondition(ex: *Expansion, lhs: *const Node, rhs: *const Node, src: ?[]const u8) ?bool {
        ex.primeMembershipFacts(ast.bareName(protocolHead(rhs)), lhs, src);
        // A name still waiting on a fact is not yet a spelling anything resolves;
        // reading it here would freeze the miss into an unresolved answer.
        if (ex.self.expansion.awaited != null) return null;
        // Conformance asks site-local impl VISIBILITY. Impls are declarations,
        // so what an undecided driver could still write is what the read waits
        // on — in the polarities the contract's kind owes (§6.9).
        const answer = ex.self.staticIsCondition(lhs, rhs);
        return if (ex.self.expansion.awaited != null) null else answer;
    }

    /// Register what a membership question names: the contract, the queried
    /// type, and every impl of that contract the program declares. The search
    /// spans the whole root list rather than what registration has reached, so
    /// the answer does not depend on where the driver sits among the
    /// declarations it asks about. A category target names no contract, and
    /// only the subject is registered.
    fn primeMembershipFacts(ex: *Expansion, contract: ?[]const u8, target: *const Node, _: ?[]const u8) void {
        const context = ex.self.lexicalContext();
        defer ex.self.restoreLexicalContext(context);
        if (ast.bareName(protocolHead(target))) |tname| ex.primeDecl(tname);
        const proto_name = contract orelse return;
        ex.primeDecl(proto_name);
        var it = ex.decidedDecls();
        while (it.next()) |decl| {
            if (decl.data != .impl_block) continue;
            const ib = decl.data.impl_block;
            if (!std.mem.eql(u8, ib.protocol_name, proto_name)) continue;
            ex.self.setDeclarationContext(decl);
            if (ib.target_type.len > 0) ex.primeDecl(ib.target_type);
        }
        it = ex.decidedDecls();
        while (it.next()) |decl| {
            if (decl.data != .impl_block) continue;
            if (!std.mem.eql(u8, decl.data.impl_block.protocol_name, proto_name)) continue;
            ex.self.setDeclarationContext(decl);
            ex.self.protocolResolver().registerImplBlock(&decl.data.impl_block, decl);
        }
    }

    /// Register the declaration `name` denotes, wherever the program authors
    /// it. Only the type-shaped declarations a membership question can name
    /// answer here; everything else stays for the scan.
    fn primeDecl(ex: *Expansion, name: []const u8) void {
        const id = ex.declarationNamed(name) orelse return;
        const decl = ex.self.program_index.declaration(id).node.?;
        const context = ex.self.lexicalContext();
        defer ex.self.restoreLexicalContext(context);
        ex.self.setAuthorContext(id);
        if (ex.mintTypeFnAlias(decl)) return;
        if (ex.primed.contains(id)) return;
        ex.primed.put(id, {}) catch @panic("out of memory");
        switch (decl.data) {
            .protocol_decl => |*pd| ex.self.registerProtocolDecl(pd),
            .struct_decl => |*sd| ex.self.registerStructDecl(sd, decl.source_file),
            .enum_decl => |*ed| ex.self.registerEnumDecl(ed),
            .union_decl => |*ud| ex.self.registerUnionDecl(ud),
            .const_decl => |cd| switch (cd.value.data) {
                .protocol_decl => |*pd| ex.self.registerProtocolDecl(pd),
                .struct_decl => |*sd| ex.self.registerStructDecl(sd, decl.source_file),
                .enum_decl => |*ed| ex.self.registerEnumDecl(ed),
                .union_decl => |*ud| ex.self.registerUnionDecl(ud),
                else => {},
            },
            else => {},
        }
    }

    /// Mint the type a type-function-bound constant (`Chosen :: pick()`) names,
    /// and answer whether `name` is one. The name denotes nothing a spelling can
    /// resolve: the constructor RUNS on the comptime VM against the decided
    /// declaration space, and its result is the binding. The mint is the alias's
    /// own writer — a resolved alias is the only evidence it happened, so a visit
    /// that parks before the ground is ready mints on resume instead.
    fn mintTypeFnAlias(ex: *Expansion, decl: *const Node) bool {
        if (decl.data != .const_decl) return false;
        const cd = decl.data.const_decl;
        if (cd.value.data != .call or !ex.typeFunctionCall(cd.value.data.call.callee)) return false;
        if (ex.self.program_index.lookupInEnvironment(.type_alias, ex.self.current_environment, cd.name)) |tid| {
            if (tid != .unresolved) return true;
        }
        if (!ex.contextReady()) return true;
        const minted = ex.self.evalComptimeType(cd.value) orelse return true;
        ex.self.putTypeAlias(ex.self.declId(.{ .const_decl = &decl.data.const_decl }, decl.source_file), cd.name, minted);
        return true;
    }

    /// Does `callee` name a non-generic function returning `Type`? That is the
    /// one call shape whose result IS a type identity, minted by evaluation
    /// rather than resolved from a spelling.
    fn typeFunctionCall(ex: *Expansion, callee: *const Node) bool {
        const fd = ex.self.calleeFunction(callee) orelse return false;
        return fd.type_params.len == 0 and lower_decl.fnReturnsTypeValue(fd);
    }

    fn declarationNamed(ex: *Expansion, name: []const u8) ?imports.DeclId {
        const env = ex.self.current_environment orelse return null;
        var resolver = ex.self.resolver();
        const selected = resolver.selectPath(name, ex.self.lookupContext(env));
        return if (selected == .selected) selected.selected.declaration else null;
    }

    fn decidedDecls(ex: *Expansion) DecidedDecls {
        return .{ .nodes = ex.decidedList() };
    }

    fn recordUntaken(ex: *Expansion, decl: *const Node, branch: *const Node, src: ?[]const u8) void {
        ex.self.expansion.recordUntaken(.{
            .branch = branch,
            .environment = ex.self.current_environment,
            .what = driverWhat(decl),
            .span = driverSpan(decl),
            .source_file = src,
        });
    }

    /// A `@error` reached in live code. A non-selected group never reaches
    /// here, which is how `std/c.sx`'s per-target tables guard their `else`
    /// arms.
    fn raise(ex: *Expansion, decl: *const Node) void {
        if (ex.raised.contains(decl)) return;
        ex.raised.put(decl, {}) catch {};
        const diags = ex.self.diagnostics orelse return;
        ex.self.setDeclarationContext(decl);
        diags.addFmt(.err, decl.span, "{s}", .{decl.data.error_directive.message});
    }
};

/// A walk over the DECIDED declaration space: what the program wrote, then
/// what taken groups have added so far. A driver asking about the program is
/// answered against both — a group already spliced is module scope.
const DecidedDecls = struct {
    nodes: []const *const Node,
    i: usize = 0,

    fn next(it: *DecidedDecls) ?*const Node {
        if (it.i == it.nodes.len) return null;
        defer it.i += 1;
        return it.nodes[it.i];
    }
};

/// The head of a protocol or type spelling: `Series(f32)` names `Series`, a
/// bare `View` names itself.
fn protocolHead(node: *const Node) *const Node {
    return if (node.data == .call) node.data.call.callee else node;
}

/// The name of the driver class in a diagnostic — what the deadlock report
/// calls the thing that cannot be decided.
fn driverWhat(decl: *const Node) []const u8 {
    return switch (decl.data) {
        .for_expr => "this `inline for`",
        .match_expr => "this `inline match`",
        else => "this `inline if`",
    };
}

/// Where the diagnostic points: the question the driver could not answer.
fn driverSpan(decl: *const Node) ast.Span {
    return switch (decl.data) {
        .if_expr => |ie| ie.condition.span,
        else => decl.span,
    };
}

/// One driver's expansion cursor: the slot its selected declarations land in,
/// and the dedup state a branch-local flat import merges against.
const Group = struct {
    ex: *Expansion,
    out: *std.ArrayList(*Node),
    ledger: *Ledger,
    defer_import_drivers: bool = false,

    /// Whether this driver's declarations still need their module-scope facts
    /// minted. A driver reached through a second view of its module produces
    /// the same declarations again, but mints nothing twice.
    fn claimRegistration(g: *Group, decl: *const Node) bool {
        if (g.ex.expanded.contains(decl)) return false;
        g.ex.expanded.put(decl, {}) catch {};
        return true;
    }

    /// Fold one driver and splice its selected group. `declared` is the
    /// per-`inline for` name ledger (null outside one); false means the
    /// expansion was abandoned after a diagnostic.
    fn expandDriver(g: *Group, decl: *const Node, src: ?[]const u8, declared: ?*std.StringHashMap([]const u8), cursor: []const u8) bool {
        const saved = g.ex.self.lexicalContext();
        defer g.ex.self.restoreLexicalContext(saved);
        g.ex.self.setDeclarationContext(decl);
        g.ex.self.expansion.registerDriver(decl, g.ex.self.environmentForSource(src), g.ex.self.program_index.declarations(), g.ex.self.program_index.module_cache);
        g.ex.just_parked = false;
        const done = g.expandDriverBody(decl, src, declared, cursor);
        // A driver that parked is not decided: it holds its contributions until
        // the fact it awaits fires and the drain folds it.
        if (g.ex.just_parked) {
            g.ex.just_parked = false;
            g.ex.parkDriver(g.*, decl, src, declared, cursor);
            return done;
        }
        // Taken, rejected, or out of iterations — the driver is decided, and
        // exactly the contributions it registered come back.
        g.ex.self.expansion.retire(decl);
        return done;
    }

    fn expandDriverBody(g: *Group, decl: *const Node, src: ?[]const u8, declared: ?*std.StringHashMap([]const u8), cursor: []const u8) bool {
        const context = g.ex.self.lexicalContext();
        defer g.ex.self.restoreLexicalContext(context);
        g.ex.self.setCurrentEnvironment(g.ex.self.expansion.driverEnvironment(decl));
        g.ex.self.current_lexical_block = decl.lexical_block;
        switch (decl.data) {
            .if_expr => |ie| {
                const folded = g.ex.fold(bool, Expansion.driveCondition, ie.condition, src);
                // A read that cannot answer yet parks the whole fold: nothing
                // is claimed, nothing is spliced, and the driver stays
                // undecided until its fact fires.
                if (folded == null and g.ex.self.expansion.awaited != null) {
                    g.ex.just_parked = true;
                    return true;
                }
                const mint = g.claimRegistration(decl);
                const is_true = folded orelse {
                    // Never silently discard the declarations of an unevaluable
                    // module-scope conditional: a live function,
                    // import, or asm block would vanish and surface as a
                    // distant unresolved-name error.
                    if (mint) {
                        if (g.ex.self.diagnostics) |diags| {
                            diags.addFmt(.err, ie.condition.span, "cannot evaluate this module-scope `inline if` condition; it must fold to a compile-time constant", .{});
                        }
                    }
                    return true;
                };
                const taken: ?*const Node = if (is_true) ie.then_branch else ie.else_branch;
                const untaken: ?*const Node = if (is_true) ie.else_branch else ie.then_branch;
                if (mint) if (untaken) |branch| g.ex.recordUntaken(decl, branch, src);
                const body = taken orelse return true;
                return g.spliceGroup(body, src, mint, declared, cursor);
            },
            .match_expr => |me| {
                const subject = g.ex.fold(Lowering.ComptimeValue, Expansion.driveValue, me.subject, src);
                if (subject == null and g.ex.self.expansion.awaited != null) {
                    g.ex.just_parked = true;
                    return true;
                }
                const mint = g.claimRegistration(decl);
                const sel = g.ex.self.selectComptimeArm(&me, subject orelse return g.unselectable(&me, mint)) orelse
                    return g.unselectable(&me, mint);
                const taken: ?*const Node = if (sel == .body) sel.body else null;
                if (mint) for (me.arms) |arm| {
                    if (taken != arm.body) g.ex.recordUntaken(decl, arm.body, src);
                };
                return g.spliceGroup(taken orelse return true, src, mint, declared, cursor);
            },
            .for_expr => |fe| return g.expandInlineFor(decl, &fe, src),
            else => return true,
        }
    }

    fn unselectable(g: *Group, me: *const ast.MatchExpr, mint: bool) bool {
        if (!mint) return true;
        if (g.ex.self.diagnostics) |diags| {
            diags.addFmt(.err, me.subject.span, "cannot evaluate this module-scope `inline match` subject; it must fold to an integer, bool, enum constant or `@host` fact", .{});
        }
        return true;
    }

    fn spliceGroup(g: *Group, body: *const Node, src: ?[]const u8, mint: bool, declared: ?*std.StringHashMap([]const u8), cursor: []const u8) bool {
        const stmts: []const *Node = if (body.data == .block)
            body.data.block.stmts
        else
            &[_]*Node{@constCast(body)};
        for (stmts) |stmt| {
            if (imports.isModuleDriver(stmt)) {
                if (!g.expandDriver(stmt, src, declared, cursor)) return false;
                continue;
            }
            g.ex.self.setDeclarationContext(stmt);
            switch (stmt.data) {
                .scope_decl => if (!g.spliceScope(stmt, src, mint)) return false,
                .error_directive => g.ex.raise(stmt),
                .import_decl => g.spliceImport(stmt, src, mint),
                .spread_decl => g.spliceSpread(stmt, src, mint),
                .asm_expr, .asm_global => g.spliceGlobalAsm(stmt, src, mint),
                else => if (!g.spliceDecl(stmt, src, mint, declared, cursor)) return false,
            }
        }
        return true;
    }

    /// A module-level `asm { "tmpl", };` inside a group was parsed by the
    /// STATEMENT parser, so it arrives as an in-function `.asm_expr` — not the
    /// `.asm_global` the top-level parser produces. Once its branch is
    /// selected the node IS module-scope global asm: retag it so lowering's
    /// `.asm_global` arm appends the template to `module.global_asm`.
    /// `parseAsmGlobal`'s top-level restrictions apply: template only.
    fn spliceGlobalAsm(g: *Group, stmt: *Node, src: ?[]const u8, mint: bool) void {
        if (stmt.data == .asm_global) {
            g.out.append(g.ex.self.alloc, stmt) catch {};
            return;
        }
        const ae = &stmt.data.asm_expr;
        if (ae.is_volatile) {
            if (mint) {
                if (g.ex.self.diagnostics) |diags| diags.addFmt(.err, stmt.span, "global (top-level) asm cannot be `volatile`", .{});
            }
            return;
        }
        if (ae.operands.len > 0 or ae.clobbers.len > 0) {
            if (mint) {
                if (g.ex.self.diagnostics) |diags| diags.addFmt(.err, stmt.span, "global (top-level) asm takes no operands, inputs, or clobbers — only a template string", .{});
            }
            return;
        }
        stmt.data = .{ .asm_global = .{ .template = ae.template } };
        stmt.source_file = src;
        g.out.append(g.ex.self.alloc, stmt) catch {};
    }

    fn spliceSpread(g: *Group, stmt: *Node, src: ?[]const u8, mint: bool) void {
        const table = g.ex.self.program_index.declarations();
        if (mint) table.recordSpread(stmt.lexical_block.?, stmt, .published) catch @panic("out of memory");
        g.emit(stmt);
        if (stmt.data.spread_decl.source.data == .import_decl) {
            g.spliceModule(stmt.data.spread_decl.source.data.import_decl, stmt, src, mint, false);
        }
    }

    /// Splice a branch-local `@import`. Its module resolved re-entrantly during
    /// import resolution and has been waiting in the module cache under the
    /// canonical path the node now carries; selecting the branch is what makes
    /// it a real edge of the importing file.
    fn spliceImport(g: *Group, stmt: *const Node, src: ?[]const u8, mint: bool) void {
        g.spliceModule(stmt.data.import_decl, stmt, src, mint, true);
    }

    fn spliceModule(g: *Group, imp: ast.ImportDecl, stmt: *const Node, src: ?[]const u8, mint: bool, plain: bool) void {
        const self = g.ex.self;
        const source = src orelse self.main_file orelse return;
        const cache = self.program_index.module_cache orelse return;
        const imported = cache.modules.get(imp.path) orelse return;

        if (mint) {
            const table = self.program_index.declarations();
            if (plain) if (stmt.lexical_block) |block| table.recordImport(block, stmt) catch @panic("out of memory");
            const graph_source = self.program_index.declarations().environment(self.environmentForSource(source).?).source;
            if (self.program_index.import_graph) |graph| {
                if (graph.getPtr(graph_source)) |set| set.put(imp.path, {}) catch {};
            }
            if (plain and imp.name == null and self.program_index.declarations().environment(self.current_environment.?).scope_path.len == 0) {
                if (self.program_index.flat_import_graph) |graph| {
                    if (graph.getPtr(graph_source)) |set| set.put(imp.path, {}) catch {};
                }
            }
        }

        if (imp.name) |ns_name| {
            const ns_node = self.alloc.create(Node) catch return;
            ns_node.* = .{
                .span = stmt.span,
                .data = .{ .namespace_decl = .{
                    .name = ns_name,
                    .decls = imported.decls,
                    .own_decls = imported.own_decls,
                    .target_module_path = imported.path,
                    .is_raw = imp.is_raw,
                } },
                .visibility = stmt.visibility,
                .lexical_block = stmt.lexical_block,
            };
            ns_node.source_file = source;
            if (mint and !g.mintFacts(ns_node, source)) return;
            // The module arrives with its own drivers, and they fold later —
            // when the alias's views are expanded. They register HERE, while
            // this driver's registration still covers what they can declare,
            // so retiring it opens no window in which nothing accounts for
            // them.
            g.ex.registerDrivers(imported.decls);
            g.emit(ns_node);
            g.ex.spliced_namespaces.append(self.alloc, .{ .node = ns_node, .importer = self.environmentForSource(source).?, .alias = ns_name }) catch @panic("out of memory");
            return;
        }

        // A flat import merges the imported module's transitive declarations
        // into the importing module's list — never into its own surface. The
        // merged list is unexpanded: this is the only place a module reached
        // solely through a branch is ever walked, so its own drivers fold here.
        if (g.ledger.kind == .own) return;
        g.ex.registerDrivers(imported.decls);
        for (imported.decls) |decl| {
            if (imports.isModuleDriver(decl)) {
                if (g.defer_import_drivers) {
                    g.out.append(self.alloc, decl) catch @panic("out of memory");
                    continue;
                }
                _ = g.expandDriver(decl, decl.source_file, null, "");
                continue;
            }
            if (decl.data == .error_directive) {
                g.ex.raise(decl);
                continue;
            }
            if (g.ledger.nodes.contains(decl)) continue;
            if (decl.data.declName()) |name| {
                if (g.ledger.names.contains(name)) {
                    if (!imports.ResolvedModule.isPerSourceDecl(decl)) continue;
                } else g.ledger.names.put(name, {}) catch {};
            }
            g.ledger.nodes.put(decl, {}) catch {};
            g.ex.decided(decl);
            g.out.append(self.alloc, decl) catch {};
        }
    }

    fn spliceScope(g: *Group, stmt: *Node, src: ?[]const u8, mint: bool) bool {
        const self = g.ex.self;
        const saved = self.lexicalContext();
        defer self.restoreLexicalContext(saved);
        if (mint) {
            if (!g.mintFacts(stmt, src.?)) return true;
            const table = self.program_index.declarations();
            const child = stmt.data.scope_decl.body_block orelse
                (table.addScopeBlock(stmt.lexical_block.?, stmt) catch @panic("out of memory"));
            for (stmt.data.scope_decl.decls) |decl| ast.stampLexicalBlock(decl, child, &table.signature_writers) catch @panic("out of memory");
            g.ex.registerDrivers(stmt.data.scope_decl.decls);
            g.ex.scope_walk.append(self.alloc, stmt) catch @panic("out of memory");
            defer _ = g.ex.scope_walk.pop();
            var out: std.ArrayList(*Node) = .empty;
            const ledger = self.alloc.create(Ledger) catch @panic("out of memory");
            ledger.* = .{ .kind = .transitive, .names = .init(self.alloc), .nodes = .init(self.alloc) };
            g.ex.ledgers.append(self.alloc, ledger) catch @panic("out of memory");
            for (g.ex.scope_walk.items) |scope| ledger.nodes.put(scope, {}) catch @panic("out of memory");
            var child_group = Group{ .ex = g.ex, .out = &out, .ledger = ledger, .defer_import_drivers = true };
            for (stmt.data.scope_decl.decls) |decl| {
                if (imports.isModuleDriver(decl)) {
                    out.append(self.alloc, decl) catch @panic("out of memory");
                } else if (!child_group.spliceGroup(decl, src, mint, null, "")) return false;
            }
            stmt.data.scope_decl.decls = out.toOwnedSlice(self.alloc) catch @panic("out of memory");
            g.ex.expandListInto(stmt.data.scope_decl.decls, .transitive, .{ .slot = &stmt.data.scope_decl.decls });
            var seen = std.AutoHashMap(*const Node, void).init(self.alloc);
            defer seen.deinit();
            g.ex.expandNamespaceNodes(stmt.data.scope_decl.decls, &seen);
        }
        g.emit(stmt);
        return true;
    }

    /// Splice one declaration AUTHORED by the group. It becomes module surface
    /// of the driver's own file: same scope entry, same provenance stamp, same
    /// raw fact and `DeclId` a textual declaration gets.
    fn spliceDecl(g: *Group, stmt: *Node, src: ?[]const u8, mint: bool, declared: ?*std.StringHashMap([]const u8), cursor: []const u8) bool {
        const self = g.ex.self;
        const source = src orelse self.main_file orelse return true;
        if (stmt.data.declName()) |name| {
            if (declared) |ledger| {
                if (ledger.get(name)) |first_cursor| {
                    if (mint) {
                        if (self.diagnostics) |diags| {
                            const id = diags.addFmtId(.err, stmt.span, "`inline for` expansion declares '{s}' more than once — a declaration group flattens into module scope", .{name});
                            diags.addNoteFmt(id, stmt.span, "first at {s}", .{first_cursor});
                            diags.addNoteFmt(id, stmt.span, "again at {s}", .{cursor});
                            diags.addHelp(id, stmt.span, "parameterize the declaration instead of re-declaring it per iteration", null);
                        }
                    }
                    return false;
                }
                ledger.put(name, cursor) catch {};
            }
        }
        stmt.source_file = source;
        imports.stampFnBodySource(stmt, source);
        if (mint and !g.mintFacts(stmt, source)) return true;
        g.emit(stmt);
        return true;
    }

    /// Place a declaration the group authored. In a transitive list it also
    /// takes part in the cross-module first-wins merge — except a per-source
    /// declaration, which must reach registration as its own module's author.
    fn emit(g: *Group, decl: *Node) void {
        if (g.ledger.kind == .transitive) {
            if (decl.data.declName()) |name| {
                if (g.ledger.names.contains(name)) {
                    if (!imports.ResolvedModule.isPerSourceDecl(decl)) return;
                } else g.ledger.names.put(name, {}) catch {};
            }
        }
        g.ledger.nodes.put(decl, {}) catch {};
        g.ex.decided(decl);
        g.out.append(g.ex.self.alloc, decl) catch {};
    }

    fn mintFacts(g: *Group, decl: *Node, source: []const u8) bool {
        const self = g.ex.self;
        const table = self.program_index.declarations();
        const env = self.environmentForSource(source).?;
        const claimed = table.claim(env, decl) catch @panic("out of memory");
        if (!claimed) {
            if (self.diagnostics) |diags|
                diags.addFmt(.err, decl.span, "duplicate top-level declaration '{s}'", .{decl.data.declName().?});
        }
        return claimed;
    }

    fn scopeCursorBinding(context: *anyopaque, node: *const Node, name: []const u8) ast.ScopeBinding {
        const ex: *Expansion = @ptrCast(@alignCast(context));
        const table = ex.self.program_index.declarations();
        const block = node.data.scope_decl.body_block.?;
        const env = table.block(block).environment;
        var resolver = ex.self.resolver();
        const candidates = @import("../../name_lookup.zig").scopeMembers(&resolver, .{
            .path = table.environment(env).scope_path,
            .context = .{ .table = table, .environment = env, .block = block },
        }, name, table.environment(env).source, ex.self.alloc) catch @panic("out of memory");
        defer ex.self.alloc.free(candidates.imported);
        if (candidates.found()) return .member;
        return if (ex.self.scopeMemberPending(.{
            .path = table.environment(env).scope_path,
            .context = .{ .table = table, .environment = env, .block = block },
        }, name)) .pending else .cursor;
    }

    fn deferScopeBinding(context: *anyopaque, scope: *Node, name: []const u8, replacement: *const Node) void {
        const ex: *Expansion = @ptrCast(@alignCast(context));
        ex.deferred_bindings.append(ex.self.alloc, .{ .scope = scope, .name = name, .replacement = replacement }) catch @panic("out of memory");
    }

    /// Expand a module-scope `inline for` into one declaration group per
    /// element of its comptime type list. The cursor binds each element as a
    /// type name, substituted through the cloned group.
    fn expandInlineFor(g: *Group, decl: *const Node, fe: *const ast.ForExpr, src: ?[]const u8) bool {
        const self = g.ex.self;
        // The iterable is a driver condition's twin — it can reach a `@run`,
        // and the same discipline applies — so it is resolved BEFORE anything
        // is claimed: a fold that parks must leave the driver exactly as it
        // found it, for the drain to run again.
        const list: ?*const ast.ArrayLiteral = if (fe.iterables.len > 0 and !fe.iterables[0].is_range)
            g.ex.fold(*const ast.ArrayLiteral, typeListLiteral, fe.iterables[0].expr, src)
        else
            null;
        if (list == null and self.expansion.awaited != null) {
            g.ex.just_parked = true;
            return true;
        }
        const mint = g.claimRegistration(decl);
        const diags = if (mint) self.diagnostics else null;
        if (fe.captures.len == 0 or fe.captures[0].name.len == 0) {
            if (diags) |d| d.addFmt(.err, decl.span, "a module-scope `inline for` needs a cursor — `inline for T in LIST {{ … }}`", .{});
            return true;
        }
        if (fe.captures[0].by_ref) {
            if (diags) |d| d.addFmt(.err, decl.span, "a type-list cursor cannot be captured by reference", .{});
            return true;
        }
        // Both cursors here are substituted spellings — a type name and an
        // index literal — not bindings that hold a value of some type.
        for (fe.captures) |cap| {
            const ta = cap.type_annotation orelse continue;
            if (diags) |d| d.addFmt(.err, ta.span, "a module-scope `inline for` cursor takes no type annotation", .{});
            return true;
        }
        const list_iterable = fe.iterables[0];
        if (list_iterable.is_range) {
            if (diags) |d| d.addFmt(.err, list_iterable.expr.span, "a module-scope `inline for` iterates a comptime type list — `inline for T in .[A, B] {{ … }}`", .{});
            return true;
        }
        const literal = list orelse {
            if (diags) |d| d.addFmt(.err, list_iterable.expr.span, "a module-scope `inline for` iterates a comptime type list — this is not an array literal or a constant bound to one", .{});
            return true;
        };

        // Elements are bare type names: the cursor is substituted into type
        // position, including an `impl`'s target-type spelling, which carries
        // no node. Instantiations reach the list through a type alias.
        for (literal.elements) |element| {
            if (ast.bareName(element) != null) continue;
            if (diags) |d| d.addFmt(.err, element.span, "a type-list element must name a type; bind an instantiation to a type alias first (`B :: Buffer(f64);`)", .{});
            return true;
        }
        for (literal.elements, 0..) |element, i| {
            const name = ast.bareName(element).?;
            for (literal.elements[0..i], 0..) |earlier, j| {
                if (!std.mem.eql(u8, ast.bareName(earlier).?, name)) continue;
                if (diags) |d| {
                    const id = d.addFmtId(.err, element.span, "type list repeats '{s}' — each element expands its own declaration group", .{name});
                    d.addNoteFmt(id, earlier.span, "first at element {d}", .{j});
                    d.addNoteFmt(id, element.span, "again at element {d}", .{i});
                }
                return true;
            }
        }

        // Declaration names produced by the expansion, with the cursor that
        // produced each — the groups share one module scope, so a name that
        // does not vary with the cursor collides with itself. A driver inside
        // the unroll can park holding it, so it outlives the unroll.
        const declared = self.alloc.create(std.StringHashMap([]const u8)) catch return true;
        declared.* = std.StringHashMap([]const u8).init(self.alloc);
        g.ex.cursors.append(self.alloc, declared) catch {};

        const bodies = g.ex.for_bodies.get(decl) orelse blk: {
            var bodies: std.ArrayList(*Node) = .empty;
            for (literal.elements, 0..) |element, i| {
                var subst = ast.Substitution.init(self.alloc);
                defer subst.deinit();
                subst.scope_shadow = .{ .context = g.ex, .select = scopeCursorBinding, .defer_binding = deferScopeBinding };
                subst.put(fe.captures[0].name, element) catch return true;
                if (fe.captures.len > 1 and fe.captures[1].name.len > 0) {
                    const index_node = self.alloc.create(Node) catch return true;
                    index_node.* = .{ .span = decl.span, .data = .{ .int_literal = .{ .value = @intCast(i) } } };
                    subst.put(fe.captures[1].name, index_node) catch return true;
                }
                const stmts: []const *Node = if (fe.body.data == .block)
                    fe.body.data.block.stmts
                else
                    &[_]*Node{fe.body};
                var iteration = std.ArrayList(*Node).empty;
                defer iteration.deinit(self.alloc);
                for (stmts) |stmt| {
                    const clone = ast.cloneWithSubst(self.alloc, stmt, &subst) catch return true;
                    if (stmt.lexical_block) |block| self.program_index.declarations().prepareExpansion(clone, block) catch @panic("out of memory");
                    iteration.append(self.alloc, clone) catch return true;
                }
                const body = self.alloc.create(Node) catch return true;
                body.* = .{
                    .span = decl.span,
                    .data = .{ .block = .{ .stmts = iteration.toOwnedSlice(self.alloc) catch return true, .produces_value = false } },
                };
                bodies.append(self.alloc, body) catch @panic("out of memory");
            }
            const result = bodies.toOwnedSlice(self.alloc) catch @panic("out of memory");
            g.ex.for_bodies.put(decl, result) catch @panic("out of memory");
            break :blk result;
        };
        for (bodies, literal.elements, 0..) |body, element, i| {
            const cursor = renderCursor(self.alloc, fe.captures, element, i) catch return true;
            if (!g.spliceGroup(body, src, mint, declared, cursor)) return false;
        }
        return true;
    }
};

fn typeListLiteral(ex: *Expansion, node: *const Node, src: ?[]const u8, depth: u8) ?*const ast.ArrayLiteral {
    if (depth > 8) return null;
    switch (node.data) {
        .array_literal => |*al| return al,
        .identifier => |id| {
            const target = constNamed(ex, id.name, src) orelse return null;
            const saved = ex.self.lexicalContext();
            defer ex.self.restoreLexicalContext(saved);
            ex.self.setDeclarationContext(target);
            return typeListLiteral(ex, target.data.const_decl.value, target.source_file, depth + 1);
        },
        .comptime_expr => |ce| return runTypeList(ex, node, ce.expr, src),
        else => return null,
    }
}

/// A `@run`-COMPUTED iterable. The run executes under the same discipline a
/// condition's does — it is the same driver class — and the types it answers
/// with are respelled as the element names the unroll substitutes, so the
/// group it expands is written exactly as a literal list's would be.
fn runTypeList(ex: *Expansion, node: *const Node, expr: *const Node, src: ?[]const u8) ?*const ast.ArrayLiteral {
    const self = ex.self;
    if (!ex.contextReady()) return null;
    const value = ex.runValue(node, expr, src, self.inferExprType(expr)) orelse return null;
    const fields = switch (value) {
        .aggregate => |f| f,
        else => return null,
    };
    var elements = std.ArrayList(*Node).empty;
    for (fields) |field| {
        const tid = field.asTypeId() orelse return null;
        const element = self.alloc.create(Node) catch return null;
        element.* = .{
            .span = expr.span,
            .data = .{ .identifier = .{ .name = self.module.types.formatTypeName(self.alloc, tid, null) } },
        };
        elements.append(self.alloc, element) catch return null;
    }
    const literal = self.alloc.create(ast.ArrayLiteral) catch return null;
    literal.* = .{ .elements = elements.toOwnedSlice(self.alloc) catch return null };
    return literal;
}

fn constNamed(ex: *Expansion, name: []const u8, src: ?[]const u8) ?*const Node {
    const env = ex.self.environmentForSource(src) orelse return null;
    var resolver = ex.self.resolver();
    const selected = resolver.selectPath(name, ex.self.lookupContext(env));
    if (selected != .selected) return null;
    const node = ex.self.program_index.declaration(selected.selected.declaration).node orelse return null;
    return if (node.data == .const_decl) node else null;
}

/// One expanded iteration's cursor bindings, rendered for diagnostics
/// ("T = Point", "T = Point, i = 1").
fn renderCursor(allocator: std.mem.Allocator, captures: []const ast.ForCapture, element: *const Node, index: usize) std.mem.Allocator.Error![]const u8 {
    const type_name = ast.bareName(element) orelse "?";
    if (captures.len > 1 and captures[1].name.len > 0) {
        return std.fmt.allocPrint(allocator, "{s} = {s}, {s} = {d}", .{ captures[0].name, type_name, captures[1].name, index });
    }
    return std.fmt.allocPrint(allocator, "{s} = {s}", .{ captures[0].name, type_name });
}
