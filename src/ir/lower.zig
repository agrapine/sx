const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const Node = ast.Node;
const types = @import("types.zig");
const inst_mod = @import("inst.zig");
const mod_mod = @import("module.zig");
const verify = @import("verify.zig");
const type_bridge = @import("type_bridge.zig");
const unescape = @import("../unescape.zig");
const parser_mod = @import("../parser.zig");
const errors = @import("../errors.zig");
const jni_descriptor = @import("jni_descriptor.zig");
const program_index_mod = @import("program_index.zig");
const resolver_mod = @import("resolver.zig");
const imports_mod = @import("../imports.zig");
const ProgramIndex = program_index_mod.ProgramIndex;
const GlobalInfo = program_index_mod.GlobalInfo;
const StructTemplate = program_index_mod.StructTemplate;
const TemplateParam = program_index_mod.TemplateParam;
const ProtocolDeclInfo = program_index_mod.ProtocolDeclInfo;
const ProtocolMethodInfo = program_index_mod.ProtocolMethodInfo;
const ModuleConstInfo = program_index_mod.ModuleConstInfo;
const TypeResolver = @import("type_resolver.zig").TypeResolver;
const ResolveEnv = @import("type_resolver.zig").ResolveEnv;
const PackResolver = @import("packs.zig").PackResolver;
const ExprTyper = @import("expr_typer.zig").ExprTyper;
const CallResolver = @import("calls.zig").CallResolver;
const GenericResolver = @import("generics.zig").GenericResolver;
const instances = @import("instances.zig");
const ProtocolResolver = @import("protocols.zig").ProtocolResolver;
const CoercionResolver = @import("conversions.zig").CoercionResolver;
const ErrorAnalysis = @import("error_analysis.zig").ErrorAnalysis;
const ErrorFlow = @import("error_flow.zig").ErrorFlow;
const ObjcLowering = @import("ffi_objc.zig").ObjcLowering;
const semantic_diagnostics = @import("semantic_diagnostics.zig");
const source_site = @import("../source_site.zig");
const contracts = @import("../contracts.zig");
const intrinsics = @import("intrinsics.zig");
const lower_error = @import("lower/error.zig");
const lower_comptime = @import("lower/comptime.zig");
const lower_template = @import("lower/template.zig");
const lower_stmt = @import("lower/stmt.zig");
const lower_control_flow = @import("lower/control_flow.zig");
const lower_decl = @import("lower/decl.zig");
const lower_expand = @import("lower/expand.zig");
const lower_worklist = @import("lower/worklist.zig");
const lower_context_ext = @import("lower/context_ext.zig");
const lower_nominal = @import("lower/nominal.zig");
const lower_protocol = @import("lower/protocol.zig");
const lower_coerce = @import("lower/coerce.zig");
const lower_ffi = @import("lower/ffi.zig");
const lower_objc_class = @import("lower/objc_class.zig");
const lower_call = @import("lower/call.zig");
const lower_binding = @import("lower/binding.zig");
const lower_cvariadic = @import("lower/cvariadic.zig");
const lower_pack = @import("lower/pack.zig");
const lower_returns = @import("lower/returns.zig");
const lower_generic = @import("lower/generic.zig");
const lower_expr = @import("lower/expr.zig");
const lower_closure = @import("lower/closure.zig");
const lower_init_plan = @import("lower/init_plan.zig");
const lower_build_block = @import("lower/build_block.zig");
const lower_juxtaposition = @import("lower/juxtaposition.zig");
const lower_open_set = @import("lower/open_set.zig");
const lower_bound = @import("lower/bound.zig");
const lower_tests = @import("lower/tests.zig");

const TypeId = types.TypeId;
const StringId = types.StringId;
const Ref = inst_mod.Ref;
const BlockId = inst_mod.BlockId;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;
const Module = mod_mod.Module;
const Builder = mod_mod.Builder;

pub const AuthoredDefault = struct {
    site: DefaultCallSite,
    environment: ?imports_mod.EnvironmentId,
    substitution: DeclSubstitution,
};

/// The generic substitution and local types a declaration's own code lowers
/// under at a use site written elsewhere.
pub const DeclSubstitution = struct {
    bindings: Bindings,
    /// The local types in view where the declaration is written.
    local_types: ?*const LocalTypes,
    locals: Locals,

    /// The locals in scope at the use site, as the declaration's code sees them.
    pub const Locals = enum {
        /// The declaration is written inside a function body: they stand for
        /// the locals of that body.
        visible,
        /// The declaration is written where none of them is in scope.
        hidden,
    };

    pub const Bindings = union(enum) {
        /// The declaration sits inside a function body, so the substitution at
        /// its use site is that body's.
        ambient,
        /// The declaration's own type bindings; null when it binds none.
        own: ?std.StringHashMap(TypeId),
        /// The bindings of the generic instance it is a member of, or of the
        /// function instance whose body declares it.
        instance: Instance,
    };

    pub const Instance = struct {
        types: ?std.StringHashMap(TypeId),
        values: ?std.StringHashMap(BoundInteger),
    };
};

/// What a generic instance binds its template's parameters to, by name: a type
/// parameter to a type, an integer parameter (`$N: u32`) to its value.
pub const InstanceBindings = struct {
    types: std.StringHashMap(TypeId),
    values: std.StringHashMap(BoundInteger),
};

/// A compile-time integer a substitution binds a name to, and the type a read
/// of the name takes: a generic instance's integer parameter at its declared
/// type, an enum comptime parameter's variant tag at its enum.
pub const BoundInteger = struct { value: i64, ty: TypeId };

/// Local type name → its declaration.
pub const LocalTypes = std.StringHashMap(LocalType);

fn putAbsentLocalTypes(view: *LocalTypes, from: *const LocalTypes) void {
    var it = from.iterator();
    while (it.next()) |e| {
        const gop = view.getOrPut(e.key_ptr.*) catch @panic("out of memory");
        if (!gop.found_existing) gop.value_ptr.* = e.value_ptr.*;
    }
}

pub const LocalType = struct {
    source: []const u8,
    decl: *const anyopaque,
};

pub const LocalTypeSite = struct {
    decl: *const Node,
    owner: LambdaOwner,
};

pub const LocalFnSite = struct {
    decl: *const ast.FnDecl,
    owner: LambdaOwner,
    /// The type bindings in force, as `instances.appendBindings` lists them:
    /// an `inline for` over types declares the function once per type.
    bindings: []const instances.Argument,

    pub const Context = struct {
        pub fn hash(_: Context, site: LocalFnSite) u64 {
            var h = std.hash.Wyhash.init(0);
            std.hash.autoHash(&h, site.decl);
            std.hash.autoHash(&h, site.owner);
            std.hash.autoHashStrat(&h, site.bindings, .DeepRecursive);
            return h.final();
        }

        pub fn eql(_: Context, a: LocalFnSite, b: LocalFnSite) bool {
            return a.decl == b.decl and std.meta.eql(a.owner, b.owner) and instances.argumentsEql(a.bindings, b.bindings);
        }
    };
};

/// The local types a type-name verdict sees: the live scopes above `floor`,
/// then `captured`, the view where the code being lowered is written.
pub const TypeView = struct {
    floor: ?*const Scope = null,
    captured: ?*const LocalTypes = null,
};

/// Call-site provenance retained while a declaration-authored default AST is
/// evaluated. Nested `@caller` markers use this instead of the default
/// expression's lexical source; ordinary names still resolve in the function
/// author's module.
pub const DefaultCallSite = struct {
    source: ?[]const u8,
    span: ast.Span,
    caller_func: ?FuncId,
    /// The call expression itself, which is what the source-site index is
    /// keyed by. Null for a synthesized call with no source node.
    node: ?*const ast.Node = null,
};

/// The declaration and source that author a concrete, non-generic struct
/// TypeId. This is compiler-internal nominal provenance used by method
/// selection; it does not change the SX type or method surface.
pub const PlainStructAuthor = struct {
    decl: *const ast.StructDecl,
    source: ?[]const u8,
};

pub const PendingStructLayout = struct {
    author: PlainStructAuthor,
    state: enum { pending, resolving } = .pending,
};

/// Identity key for a materialized protocol/concrete dispatch table. The
/// concrete TypeId (not its display name) keeps two modules' same-named
/// structs from sharing thunks or a vtable global.
pub const ProtocolConcreteKey = struct {
    /// Exact nullary-protocol nominal identity. Parameterized runtime
    /// instances use `.unresolved` and are distinguished by their canonical
    /// mangled `protocol_name` (their names already include nominal args).
    protocol: TypeId,
    protocol_name: types.StringId,
    concrete: TypeId,
};

/// The identity that a call through an erased value dispatches on.
pub const ProtocolKey = struct {
    /// Exact nullary-protocol nominal identity. A parameterized runtime
    /// instance has none, and its canonical mangled `protocol_name` tells it
    /// apart.
    protocol: ?TypeId,
    protocol_name: types.StringId,
};

/// Identity key for one method supplied by an explicit, non-parameterized
/// protocol impl. Protocol is part of the key because one concrete type may
/// implement same-named methods for distinct protocols.
pub const ProtocolImplMethodKey = struct {
    protocol: TypeId,
    protocol_name: types.StringId,
    concrete: TypeId,
    method: types.StringId,
};

pub const ProtocolImplMethod = struct {
    fd: *const ast.FnDecl,
    concrete: TypeId,
    source: ?[]const u8,
    is_synthesized_default: bool,
};

/// Method-lookup domain active while lowering one synthesized protocol-default
/// body. Calls on the matching concrete receiver resolve against that exact
/// protocol impl before ordinary inherent lookup. Function-body lowering
/// replaces this value at every re-entry, so nested ordinary/explicit bodies
/// never inherit a default body's dispatch rules.
pub const ProtocolDefaultDispatchDomain = struct {
    protocol: TypeId,
    protocol_name: types.StringId,
    concrete: TypeId,
};

/// Stack-allocated dependency chain for module-constant folding and lowering.
/// The environment distinguishes same-named constants.
pub const ConstFoldFrame = struct {
    name: []const u8,
    environment: ?imports_mod.EnvironmentId,
    parent: ?*const ConstFoldFrame,
};

/// An `inline for` range cursor bound for the current iteration, innermost
/// first.
pub const RangeCursor = struct {
    name: []const u8,
    value: i64,
    parent: ?*const RangeCursor,
};

pub fn constFoldFrameContains(frame: ?*const ConstFoldFrame, name: []const u8, environment: ?imports_mod.EnvironmentId) bool {
    var cur = frame;
    while (cur) |c| : (cur = c.parent) {
        if (std.mem.eql(u8, c.name, name) and c.environment == environment) return true;
    }
    return false;
}

/// Folding context for a SOURCE-AWARE module-const EXPRESSION RHS.
/// The leaf-resolution twin of `program_index.ModuleConstCtx`, but every leaf
/// name resolves through the querying source's OWN const author
/// (`selectModuleConst`, own-wins / ambiguous) instead of the GLOBAL last-wins
/// `module_const_map`. This is what makes a same-name shadow's RHS chain
/// (`K :: M + 1`, with `M` a same-name shadow too) fold `M` to the SELECTED
/// author's `M` — coherently for a const used as a value AND as an array
/// dimension / count. `frame` is the cyclic-definition guard.
pub const SourceConstCtx = struct {
    lowering: *Lowering,
    frame: ?*const ConstFoldFrame,
    pub fn lookupDimName(self: SourceConstCtx, name: []const u8) ?i128 {
        return self.lowering.foldSourceConstInt(name, self.frame);
    }
    pub fn lookupPackLen(self: SourceConstCtx, name: []const u8) ?i64 {
        return self.lowering.lookupPackLen(name);
    }
    pub fn typeLimitInt(self: SourceConstCtx, receiver: *const Node, field: []const u8) ?i128 {
        return self.lowering.typeLimitInt(receiver, field);
    }
    pub fn untypedLeaf(self: SourceConstCtx, node: *const Node) ?program_index_mod.Untyped {
        const saved = self.lowering.scope;
        self.lowering.scope = null;
        defer self.lowering.scope = saved;
        return self.lowering.untypedLeaf(node);
    }
    pub fn floatLeafType(self: SourceConstCtx, node: *const Node) ?TypeId {
        const saved = self.lowering.scope;
        self.lowering.scope = null;
        defer self.lowering.scope = saved;
        return self.lowering.floatLeafType(node);
    }
    pub fn adoptFloatValue(self: SourceConstCtx, value: f64, ty: TypeId, span: ast.Span) f64 {
        return self.lowering.adoptFloatValue(value, ty, span);
    }
    pub fn lookupFloatName(self: SourceConstCtx, name: []const u8) ?f64 {
        return self.lowering.foldSourceConstFloat(name, self.frame);
    }
    pub fn nameIsFloatTyped(self: SourceConstCtx, name: []const u8) bool {
        return self.lowering.sourceConstIsFloatTyped(name, self.frame);
    }
    pub fn lookupConstAggLen(self: SourceConstCtx, name: []const u8) ?i64 {
        return self.lowering.foldConstAggLen(name, self.frame, true);
    }
    pub fn lookupConstArrayElem(self: SourceConstCtx, name: []const u8, idx: i64, span: ?ast.Span) ?i128 {
        return self.lowering.foldConstArrayElem(name, idx, span, self.frame);
    }
    pub fn lookupConstStructField(self: SourceConstCtx, name: []const u8, field: []const u8, span: ?ast.Span) ?i128 {
        if (self.lowering.foldComptimeStructField(name, field)) |v| return v;
        return self.lowering.foldConstStructField(name, field, span, self.frame);
    }
    pub fn evalConstCallInt(self: SourceConstCtx, node: *const Node) ?i64 {
        if (self.lowering.fieldCall(node) != null) return self.lowering.foldFieldInt(node, self.frame);
        return self.lowering.evalConstCallInt(node);
    }
    pub fn evalConstFieldAccessInt(self: SourceConstCtx, node: *const Node) ?i64 {
        return self.lowering.evalConstFieldAccessInt(node);
    }
    pub fn lookupQualifiedConst(self: SourceConstCtx, ns: []const u8, field: []const u8) ?i128 {
        return self.lowering.foldQualifiedConstInt(ns, field, self.frame);
    }
    pub fn lookupQualifiedConstFloat(self: SourceConstCtx, ns: []const u8, field: []const u8) ?f64 {
        return self.lowering.foldQualifiedConstFloat(ns, field, self.frame);
    }
    pub fn qualifiedNameIsFloatTyped(self: SourceConstCtx, ns: []const u8, field: []const u8) bool {
        return self.lowering.qualifiedConstIsFloatTyped(ns, field, self.frame);
    }
    pub fn lookupQualifiedConstNode(self: SourceConstCtx, node: *const Node) ?i128 {
        return self.lowering.foldQualifiedConstNodeInt(node, self.frame);
    }
    pub fn lookupQualifiedConstNodeFloat(self: SourceConstCtx, node: *const Node) ?f64 {
        return self.lowering.foldQualifiedConstNodeFloat(node, self.frame);
    }
    pub fn qualifiedNodeIsFloatTyped(self: SourceConstCtx, node: *const Node) bool {
        return self.lowering.qualifiedConstNodeIsFloatTyped(node, self.frame);
    }
};

/// Folding context for a VALUE position: a node the ordinary lowering answers
/// when the fold declines. Each leaf folds as it does in the body, but a layout
/// query that waits on the open-set freeze declines instead of being refused.
pub const ValueFoldCtx = struct {
    lowering: *Lowering,
    pub fn lookupDimName(self: ValueFoldCtx, name: []const u8) ?i128 {
        return self.lowering.lookupDimName(name);
    }
    pub fn lookupPackLen(self: ValueFoldCtx, name: []const u8) ?i64 {
        return self.lowering.lookupPackLen(name);
    }
    pub fn typeLimitInt(self: ValueFoldCtx, receiver: *const Node, field: []const u8) ?i128 {
        return self.lowering.typeLimitInt(receiver, field);
    }
    pub fn untypedLeaf(self: ValueFoldCtx, node: *const Node) ?program_index_mod.Untyped {
        return self.lowering.untypedLeaf(node);
    }
    pub fn floatLeafType(self: ValueFoldCtx, node: *const Node) ?TypeId {
        return self.lowering.floatLeafType(node);
    }
    pub fn adoptFloatValue(self: ValueFoldCtx, value: f64, ty: TypeId, span: ast.Span) f64 {
        return self.lowering.adoptFloatValue(value, ty, span);
    }
    pub fn lookupFloatName(self: ValueFoldCtx, name: []const u8) ?f64 {
        return self.lowering.lookupFloatName(name);
    }
    pub fn nameIsFloatTyped(self: ValueFoldCtx, name: []const u8) bool {
        return self.lowering.nameIsFloatTyped(name);
    }
    pub fn lookupConstAggLen(self: ValueFoldCtx, name: []const u8) ?i64 {
        return self.lowering.lookupConstAggLen(name);
    }
    pub fn lookupConstArrayElem(self: ValueFoldCtx, name: []const u8, idx: i64, span: ?ast.Span) ?i128 {
        return self.lowering.lookupConstArrayElem(name, idx, span);
    }
    pub fn lookupConstStructField(self: ValueFoldCtx, name: []const u8, field: []const u8, span: ?ast.Span) ?i128 {
        return self.lowering.lookupConstStructField(name, field, span);
    }
    pub fn evalConstCallInt(self: ValueFoldCtx, node: *const Node) ?i64 {
        return self.lowering.foldConstCallInt(node, .value);
    }
    pub fn evalConstFieldAccessInt(self: ValueFoldCtx, node: *const Node) ?i64 {
        return self.lowering.evalConstFieldAccessInt(node);
    }
    pub fn lookupQualifiedConst(self: ValueFoldCtx, ns: []const u8, field: []const u8) ?i128 {
        return self.lowering.lookupQualifiedConst(ns, field);
    }
    pub fn lookupQualifiedConstFloat(self: ValueFoldCtx, ns: []const u8, field: []const u8) ?f64 {
        return self.lowering.lookupQualifiedConstFloat(ns, field);
    }
    pub fn qualifiedNameIsFloatTyped(self: ValueFoldCtx, ns: []const u8, field: []const u8) bool {
        return self.lowering.qualifiedNameIsFloatTyped(ns, field);
    }
    pub fn lookupQualifiedConstNode(self: ValueFoldCtx, node: *const Node) ?i128 {
        return self.lowering.lookupQualifiedConstNode(node);
    }
    pub fn lookupQualifiedConstNodeFloat(self: ValueFoldCtx, node: *const Node) ?f64 {
        return self.lowering.lookupQualifiedConstNodeFloat(node);
    }
    pub fn qualifiedNodeIsFloatTyped(self: ValueFoldCtx, node: *const Node) bool {
        return self.lowering.qualifiedNodeIsFloatTyped(node);
    }
};

// ── Scope ───────────────────────────────────────────────────────────────

/// The identity of one declared binding. Flow narrowing proves a BINDING
/// present, never a spelling, so a declaration shadowing a proven name has no
/// proof of its own.
pub const BindingId = enum(u64) { _ };

/// One argument of a call being lowered. `call` numbers that lowering, so two
/// lowerings of one call site never share it.
pub const CallArgument = struct { call: u32, index: u32 };

/// A binding proven present at one or more optional layers, with the call
/// arguments each layer's proof was made in.
pub const Narrowing = struct { binding: BindingId, proofs: []const []const CallArgument };

/// A deferred cleanup body with the narrowing proofs standing where it was registered.
pub const DeferEntry = struct { expr: *const ast.Node, narrowed: []const Narrowing };

/// A call being lowered; `receiver` is the dot-call object it passes as its
/// first argument.
pub const OpenCall = struct { id: u32, call: *const ast.Call, receiver: ?*const ast.Node = null };

pub const LiteralLocal = struct {
    binding: BindingId,
    name: []const u8,
    init: *const ast.Node,
};

pub const Binding = struct {
    /// Where a NON-ALLOCA binding came from. Drives the shape-specific
    /// "cannot assign" diagnostic: a for-loop
    /// element can point at the `*x` by-ref spelling, while a range index /
    /// match payload / catch binding has no container storage to write back
    /// into and gets copy-into-a-`:=`-local advice only; a function-local
    /// `::` const gets the constant-family message. `.other` covers synthetic
    /// receivers / temp bindings that never legitimately reach an assignment
    /// target.
    pub const Origin = enum {
        other,
        /// Function-local `x :: 5` (lowerConstDecl) — immutable constant.
        local_const,
        /// A comptime value parameter, bound to the value its call fixes —
        /// immutable.
        comptime_param,
        /// `for x in xs` by-value element — container-backed; `*x` exists.
        for_element,
        /// `for i in 0..N` / paired range cursor (runtime or inline-for) —
        /// the position has no storage (`*` on a range capture is an error).
        range_index,
        /// Match-arm payload / optional-match binding.
        match_payload,
        /// `catch |e|` error binding.
        catch_err,
        /// `inline for x in xs` pack-element alias (`alias_node` is also set).
        pack_elem_alias,
        /// `inline for field in @typeInfo(T).<kind>.fields` member alias
        /// (`alias_node` is also set).
        reflected_member_alias,
        /// `x := v` of a `void` value whose written type is a type parameter
        /// the instance binds to `void`. It holds no storage: an assignment
        /// of a `void` value evaluates the value and stores nothing.
        void_local,
    };

    /// Null until `Scope.put` introduces the binding; a binding value moved
    /// into another scope keeps the identity it already has.
    id: ?BindingId = null,
    ref: Ref,
    ty: TypeId,
    is_alloca: bool, // true if ref is a pointer that needs load
    is_ref_capture: bool = false, // `for *x in xs` — `ref` is `*elem`; auto-deref in value positions
    /// An `inline for` element capture is an AST ALIAS for the synthesized
    /// `<iterable>[<i>]` of the current unroll iteration (`ref` is `.none`).
    /// Identifier consumers substitute this node, so the capture inherits the
    /// element's full semantics — concrete-arg substitution, typing, and the
    /// interface-only constraint check. A name return inference binds aliases
    /// what it is declared from (`returns.Locals`).
    alias_node: ?*ast.Node = null,
    /// The scope `alias_node` types under: the one in force where the name was
    /// declared, which never holds the name itself. Null types it under the
    /// name's use.
    alias_scope: ?*Scope = null,
    /// A destructure target: the element at this position of the value
    /// `alias_node` names.
    alias_element: ?u32 = null,
    /// A local constant a return inference binds: what it is declared from,
    /// and the scope that reads it, kept once its type is known.
    constant_of: ?*ast.Node = null,
    constant_scope: ?*Scope = null,
    origin: Origin = .other,
    untyped: ?program_index_mod.Untyped = null,
    /// An untyped integer local constant's exact value, which each read folds
    /// at its own type; `ref` holds its low 64 bits as an `i64`.
    untyped_integer: ?i128 = null,
    /// A `:=` local initialized from an untyped string constant: that initializer.
    literal_init: ?*const ast.Node = null,
    /// A local `::` constant, a comptime parameter or a `for` element that
    /// names no storage a slice can view, judged where it is bound.
    temporary: bool = false,
    /// The binding names a C `va_list` this frame BORROWS — an incoming
    /// boundary parameter. Its caller opened it and ends it, so `@vaStart` /
    /// `@vaEnd` here would act on another frame's list.
    borrowed_cursor: bool = false,

    /// Whether the binding is a constant, its value fixed where it is bound.
    pub fn isConstant(b: Binding) bool {
        return b.origin == .local_const or b.origin == .comptime_param;
    }
};

// `init` / `deinit` / `put` are pub so collaborator unit tests (e.g.
// calls.test.zig) can stand up a lexical scope and exercise the
// scope-dependent call forms (closure / fn-pointer callees) without
// driving a full function lowering.
pub const Scope = struct {
    map: std.StringHashMap(Binding),
    fn_names: std.StringHashMap([]const u8), // bare name → mangled name for local functions
    type_names: LocalTypes,
    /// The first declaration of every local type name the block declares,
    /// whether or not it is declared yet.
    block_types: LocalTypes,
    parent: ?*Scope,
    /// Where `put` takes a new binding's identity from.
    next_binding_id: *u64,
    /// What a value binding reached by crossing this scope is.
    boundary: Boundary = .none,
    /// For a `comptime_eval` boundary: the function the bindings above it
    /// belong to. Null for an evaluation no function is built around, as in a
    /// return inference.
    owner: ?FuncId = null,

    pub const Boundary = enum {
        /// Ordinary nesting — a binding above is in scope.
        none,
        /// The ROOT scope of a NESTED `::` static function's body (a
        /// `f :: () {…}` declared inside another function). It keeps its
        /// `parent` chain so SIBLING nested fns (`fn_names`) and comptime
        /// constants still resolve, but a plain VALUE binding above it is an
        /// enclosing local/param/const the static fn has no env to reach.
        nested_fn,
        /// The ROOT scope of a lambda body. The body reads its parameters, its
        /// own locals, and its `_{ … }` fields; the chain above is walked only
        /// by the boundary lookups, which name the env field to write.
        lambda,
        /// The ROOT scope of a compile-time evaluation over an enclosing body.
        /// A value binding above it belongs to `owner`, whose refs the
        /// evaluation's function cannot read: a local constant's value is
        /// emitted again, and any other binding is a runtime value, which has
        /// none at compile time. A return inference's local constant has no
        /// ref, and reads as what it is declared from.
        comptime_eval,
    };

    pub fn init(alloc: Allocator, parent: ?*Scope, next_binding_id: *u64) Scope {
        return .{
            .map = std.StringHashMap(Binding).init(alloc),
            .fn_names = std.StringHashMap([]const u8).init(alloc),
            .type_names = LocalTypes.init(alloc),
            .block_types = LocalTypes.init(alloc),
            .parent = parent,
            .next_binding_id = next_binding_id,
        };
    }

    pub fn deinit(self: *Scope) void {
        self.map.deinit();
        self.fn_names.deinit();
        self.type_names.deinit();
        self.block_types.deinit();
    }

    pub fn put(self: *Scope, name: []const u8, binding: Binding) void {
        var declared = binding;
        if (declared.id == null) {
            declared.id = @enumFromInt(self.next_binding_id.*);
            self.next_binding_id.* += 1;
        }
        self.map.put(name, declared) catch unreachable;
    }

    /// `lookup`'s binding in place, so a lazy binding is typed once.
    pub fn lookupPtr(self: *Scope, name: []const u8) ?*Binding {
        if (self.map.getPtr(name)) |b| return b;
        if (self.boundary == .lambda) return null;
        if (self.parent) |p| return p.lookupPtr(name);
        return null;
    }

    pub fn bindingId(self: *const Scope, name: []const u8) ?BindingId {
        const b = self.lookup(name) orelse return null;
        return b.id;
    }

    pub fn lookup(self: *const Scope, name: []const u8) ?Binding {
        if (self.map.get(name)) |b| return b;
        if (self.boundary == .lambda) return null;
        if (self.parent) |p| return p.lookup(name);
        return null;
    }

    /// A value-binding lookup that also reports the boundary the binding was
    /// reached ACROSS. A static nested `::` fn has no environment and a lambda
    /// body has only its env, so such a binding is one neither can legitimately
    /// read — the identifier site turns a non-`.none` `crossed` into the
    /// tailored diagnostic instead of silently emitting the dead Ref.
    /// `binding` is null when the name is absent entirely (the ordinary
    /// unresolved path); non-null with `crossed == .none` is a normal in-scope
    /// hit.
    /// `owner` is the function a binding reached across a `comptime_eval`
    /// boundary belongs to.
    pub const ScopedBinding = struct {
        binding: ?Binding,
        crossed: Boundary,
        owner: ?FuncId = null,

        /// The function a local constant reached across a `comptime_eval`
        /// boundary belongs to; its value, not its ref, is what the
        /// evaluation reads.
        pub fn constantOwner(sb: ScopedBinding) ?FuncId {
            const b = sb.binding orelse return null;
            return if (sb.crossed == .comptime_eval and b.isConstant()) sb.owner else null;
        }
    };
    pub fn lookupBoundary(self: *const Scope, name: []const u8) ScopedBinding {
        var s: ?*const Scope = self;
        var crossing = Crossing{};
        while (s) |sc| : (s = sc.parent) {
            if (sc.map.get(name)) |b| return .{ .binding = b, .crossed = crossing.of(b), .owner = crossing.owner };
            crossing.cross(sc);
        }
        return .{ .binding = null, .crossed = .none };
    }

    /// The boundaries a lookup has crossed so far.
    const Crossing = struct {
        first: Boundary = .none,
        evaluation: bool = false,
        owner: ?FuncId = null,

        fn cross(c: *Crossing, sc: *const Scope) void {
            if (sc.boundary == .comptime_eval) {
                c.evaluation = true;
                c.owner = sc.owner;
            } else if (c.first == .none) c.first = sc.boundary;
        }

        fn of(c: Crossing, b: Binding) Boundary {
            if (c.first != .none) return c.first;
            if (!c.evaluation or b.constant_of != null) return .none;
            return .comptime_eval;
        }
    };

    pub fn lookupFn(self: *const Scope, name: []const u8) ?[]const u8 {
        if (self.fn_names.get(name)) |mangled| return mangled;
        if (self.boundary == .lambda) return null;
        if (self.parent) |p| return p.lookupFn(name);
        return null;
    }

    /// What `name` resolves to at the NEAREST scope level that declares it
    /// in EITHER local namespace: the value-binding map or the local-fn
    /// table (nested `name :: (…) {…}` decls). Shadowing is by DEPTH
    /// (specs §Variable Shadowing — innermost wins), never by namespace:
    /// an inner nested fn shadows an outer callable var and vice versa,
    /// which the independent full-chain walks of `lookup` / `lookupFn`
    /// cannot express. Within a single level the
    /// value binding wins; both coexisting at one level is a same-scope
    /// redeclaration shape, not a shadowing one.
    pub const NearestName = union(enum) {
        binding: Binding,
        /// Mangled name of the nested local fn — dispatch resolves it
        /// through the top-level fn tables exactly as `lookupFn` callers do.
        local_fn: []const u8,
    };

    pub fn lookupNearest(self: *const Scope, name: []const u8) ?NearestName {
        var s: ?*const Scope = self;
        while (s) |sc| : (s = sc.parent) {
            if (sc.map.get(name)) |b| return .{ .binding = b };
            if (sc.fn_names.get(name)) |m| return .{ .local_fn = m };
            if (sc.boundary == .lambda) return null;
        }
        return null;
    }

    /// `lookupNearest` + the boundary report: call-site dispatch needs BOTH the
    /// nearest-declaration verdict and which boundary that declaration lives
    /// across. A `.local_fn` found across one is a SIBLING nested fn — static,
    /// legally callable. A `.binding` found across it is an enclosing local
    /// (closure value, fn pointer, anything) the body cannot reach — the call
    /// site diagnoses instead of dispatching through the dead Ref (Bus error).
    pub const NearestBoundary = struct { near: NearestName, crossed: Boundary, owner: ?FuncId = null };
    pub fn lookupNearestBoundary(self: *const Scope, name: []const u8) ?NearestBoundary {
        var s: ?*const Scope = self;
        var crossing = Crossing{};
        while (s) |sc| : (s = sc.parent) {
            if (sc.map.get(name)) |b| return .{ .near = .{ .binding = b }, .crossed = crossing.of(b), .owner = crossing.owner };
            if (sc.fn_names.get(name)) |m| return .{ .near = .{ .local_fn = m }, .crossed = crossing.first };
            crossing.cross(sc);
        }
        return null;
    }
};

pub fn nameVisibleOverEdges(
    declarations: ?*imports_mod.DeclTable,
    graph: ?*std.StringHashMap(std.StringHashMap(void)),
    environment: ?imports_mod.EnvironmentId,
    name: []const u8,
) bool {
    const table = declarations orelse return true;
    const env = environment orelse return true;
    const own_scope = table.environment(env);
    if (own_scope.names.contains(name)) return true;
    const g = graph orelse return true;
    const direct = table.directImports(g, env) orelse return true;
    var it = direct.iterator();
    while (it.next()) |kv| {
        const dep = table.fileScope(kv.key_ptr.*) orelse continue;
        if (dep.names.get(name)) |id| if (table.get(id).visibility == .public) return true;
    }
    return false;
}

/// The operand of an explicit `as T` or `xx`, which the cast converts. Only an
/// untyped constant operand truncates by request; a literal inside a typed
/// operand must fit the type it takes.
pub const CastOperand = enum { typed, untyped };

/// How a missed name was read. A dot-call reads only a dot-callable declaration.
pub const NameRead = enum { bare, dot_call };

fn dotCallable(info: imports_mod.DeclInfo) bool {
    if (info.kind == .ufcs_alias) return true;
    const ref = info.ref orelse return false;
    return ref == .fn_decl and ref.fn_decl.is_ufcs;
}

// ── Lowering ────────────────────────────────────────────────────────────

/// The body a written literal's env type is minted for: a function instance —
/// a declared, generic, pack or inlined comptime body, numbered in
/// `instance_owners` — which exists before its function does, or, outside any
/// instance, the function being built.
pub const LambdaOwner = union(enum) { instance: u32, function: ?FuncId };

/// A literal belongs to the body forming it, including inside initializer thunks.
pub const LambdaKey = struct { lam: *const ast.Lambda, owner: LambdaOwner };

/// A written literal an env type was named for, and the file it is written in.
pub const EnvLambda = struct { lam: *const ast.Lambda, source_file: ?[]const u8 };

/// How many `poison`s a body holds that no reported error explains, and where
/// the first one is.
pub const PoisonSite = struct {
    count: u32,
    span: inst_mod.Span,
    source_file: ?[]const u8,
};

/// A body a fold attempt finished before its first wait, with what returns it
/// to its stub.
pub const FoldBody = union(enum) {
    /// A declared function or method: its slot takes back `stub`.
    declared: struct { func: FuncId, stub: Function, name: []const u8 },
    /// A function lowered under `name` with no declared slot, a body-local
    /// one: it returns to an extern stub under that name.
    local: struct { func: FuncId, name: []const u8 },
    /// A generic or pack instance: it leaves `cache`.
    instance: struct { func: FuncId, cache: *instances.Cache(FuncId), key: instances.Key },
    /// A lambda: it leaves `unique_lambdas`, or its formation's instances,
    /// and the next lowering of its literal in the same body takes its slot.
    lambda: struct { func: FuncId, key: LambdaKey },
    /// A compile-time evaluation's wrapper: its reader lowers a new one.
    wrapper: FuncId,
    /// A protocol thunk: its vtable slot is null until a fill makes it again.
    thunk: struct { func: FuncId, vtable: *lower_protocol.ConcreteVtable, slot: usize },
    /// A `@run` module constant: it leaves the program index, and its global
    /// no longer runs `wrapper`, which has a record of its own.
    constant: struct { declaration: imports_mod.DeclId, global: inst_mod.GlobalId, wrapper: FuncId },

    pub fn func(body: FoldBody) FuncId {
        return switch (body) {
            .declared => |d| d.func,
            .local => |l| l.func,
            .instance => |i| i.func,
            .lambda => |l| l.func,
            .wrapper => |f| f,
            .thunk => |t| t.func,
            .constant => |c| c.wrapper,
        };
    }
};

/// A refusal of a return nothing typed: the diagnostic, and the body it is
/// about.
pub const FoldRefusal = struct {
    diagnostic: usize,
    func: FuncId,
};

/// A call through a protocol that a fold attempt lowered before its first
/// wait: the body that holds it, and the slot it reads.
pub const FoldDispatch = struct {
    func: FuncId,
    dispatch: *const lower_protocol.ProtocolDispatch,
    slot: usize,
};

/// Where a fold attempt's records begin.
pub const FoldMark = struct {
    bodies: usize,
    refusals: usize,
    dispatches: usize,
};

/// A top-level nominal author's location: its declaring environment when
/// import facts are wired, else its source file.
pub const NominalAuthor = struct {
    environment: ?imports_mod.EnvironmentId,
    source: ?[]const u8,

    pub fn eql(a: NominalAuthor, b: NominalAuthor) bool {
        if (a.environment != null and b.environment != null) return a.environment.? == b.environment.?;
        if (a.source == null and b.source == null) return true;
        if (a.source != null and b.source != null) return std.mem.eql(u8, a.source.?, b.source.?);
        return false;
    }
};

/// A function a static initializer names by address. `shadow` is set when
/// the author is not the one its bare name keys.
pub const StaticFnRef = struct {
    fd: *const ast.FnDecl,
    fid: FuncId,
    name: []const u8,
    shadow: bool,
};

pub const Lowering = struct {
    module: *Module,
    builder: Builder,
    alloc: Allocator,
    scope: ?*Scope = null,
    break_target: ?BlockId = null,
    continue_target: ?BlockId = null,
    loop_defer_base: usize = 0, // defer-stack height at the innermost loop's body start (break/continue drain to here)
    cast_operand: ?CastOperand = null,
    /// The node a cast's destination reaches as its target: a typed cast
    /// operand, and each operand a reached node computes its value from at its
    /// own target (see `reachOperand`).
    cast_reached: ?*const Node = null,
    /// The `==`/`!=` whose operands `lowerBinaryOp` is lowering. A bare `.X`
    /// operand of it names the variant's tag alone, payload or not.
    equality: ?*const ast.BinaryOp = null,
    /// The inferred type of the arithmetic, bitwise or shift operation
    /// `lowerBinaryOp` lowered last, which its parent operation reads in place
    /// of typing that operand's subtree.
    lowered_operation: ?LoweredOperation = null,
    block_counter: u32 = 0,
    /// How many times each name `lower_closure.literalName` gave was asked again.
    literal_names: std.StringHashMapUnmanaged(u32) = .empty,
    comptime_counter: u32 = 0,
    /// Hands out `BindingId`s to every scope this lowering builds. It is NOT
    /// part of the per-body state the nested-body guards save and restore: an
    /// identity reused across two bodies would carry one body's presence proof
    /// into the other.
    next_binding_id: u64 = 0,
    /// Transient: the user-facing const name of the body-local `@run` currently
    /// being lowered (`L :: @run f()`), so `lowerInlineComptime` can stamp the
    /// `__ct` wrapper's `comptime_display_name` for a friendly comptime-init
    /// failure diagnostic. Set/cleared around the const's value
    /// lowering; null for a bare inline `@run`.
    comptime_const_name: ?[]const u8 = null,
    main_file: ?[]const u8 = null, // path of the main file; imported functions are declared extern
    /// Source-site index over the program's declarations, built once (see
    /// `src/source_site.zig`). `@caller` reads a call's site from it.
    site_index: ?*source_site.SiteIndex = null,
    /// The library roots import resolution searched. `contracts` needs them to
    /// tell a canonical `@` declaration from a same-named file elsewhere.
    stdlib_paths: []const []const u8 = &.{},
    /// The compilation drives a build, so the stdlib build driver is one of its
    /// roots (`isBuildRoot`).
    drives_build: bool = false,
    resolved_root: ?*const Node = null, // full AST root (for building comptime modules)
    comptime_param_nodes: ?std.StringHashMap(lower_comptime.ComptimeArgument) = null, // active comptime substitutions
    /// Impl binders to seed a monomorphization with: a blanket impl's method
    /// signature spells the impl's own binders (`$T` in
    /// `impl @BuildSink($T) for Sink($T)`), and only the carrier's
    /// instantiation can say what they are. Set around a dispatch to such a
    /// method; null everywhere else.
    impl_binder_seed: ?*const std.StringHashMap(TypeId) = null,
    /// The env struct a `|…|_{ … }` literal IS, mapped to the function it calls.
    /// A type answers here exactly when it is some literal's own unique type.
    unique_lambdas: std.AutoHashMap(TypeId, lower_closure.UniqueLambda),
    /// The unique lambda that calls a callable of the key type and returns its
    /// result as the success of `(R, !error {})`: the callable a `!$E` bound
    /// takes from a callable with no channel.
    lifted_callables: std.AutoHashMap(TypeId, TypeId),
    /// Lambdas and compile-time evaluation wrappers whose body ended while
    /// the current fold attempt awaited.
    awaited_bodies: std.ArrayList(FuncId) = .empty,
    /// The `poison`s each function's body holds that were emitted while no
    /// error stood.
    poisons_before_error: std.AutoHashMapUnmanaged(FuncId, PoisonSite) = .empty,
    /// The bodies and `@run` constants the fold attempts in progress finished
    /// before their first wait.
    fold_bodies: std.ArrayList(FoldBody) = .empty,
    /// The refusals of a return nothing typed that the fold attempts in
    /// progress reported before their first wait.
    fold_refusals: std.ArrayList(FoldRefusal) = .empty,
    /// The calls through a protocol that the fold attempts in progress lowered
    /// before their first wait.
    fold_dispatches: std.ArrayList(FoldDispatch) = .empty,
    /// The slot of each lambda a fold attempt returned to its stub, by its
    /// literal and the body forming it.
    returned_lambdas: std.AutoHashMapUnmanaged(LambdaKey, FuncId) = .empty,
    /// The `impl (sig) for T` a nominal carries, by conformer TypeId. A nominal
    /// holds at most one, so the map is the coherence check as well as the
    /// dispatch table.
    callable_nominals: std.AutoHashMap(TypeId, lower_protocol.CallableNominal),
    /// The `@callPtr` trampoline synthesized for a callable type, so one type
    /// persists through one trampoline however many times `closure` erases it.
    persist_trampolines: std.AutoHashMap(TypeId, inst_mod.FuncId),
    /// The thunk each function-pointer type erases to `Closure` through.
    fn_pointer_thunks: std.AutoHashMap(TypeId, inst_mod.FuncId),
    /// The function `==` calls for a struct or payload enum, in the order the
    /// functions were opened.
    equality_functions: std.AutoArrayHashMapUnmanaged(TypeId, inst_mod.FuncId) = .empty,
    /// Declared open sets, by DECLARATION (spec: Open Sets). The declarations ARE
    /// the registry: there is no enrollment API, and which set a name means is a
    /// question about which declaration it reaches.
    open_sets: std.AutoHashMap(*const ast.OpenSetDecl, lower_open_set.Set),
    /// Reverse lookup: the set a type IS.
    open_set_by_type: std.AutoHashMap(TypeId, *const ast.OpenSetDecl),
    /// The set a member type joins — one per type.
    open_variant_of: std.AutoHashMap(TypeId, *const ast.OpenSetDecl),
    /// Members that hold a set BY VALUE, keyed by the set they hold: growing that
    /// set grows them, and therefore the sets they belong to.
    open_set_dependents: std.AutoHashMap(TypeId, std.ArrayList(lower_open_set.Dependent)),
    /// Sets whose layout is being recomputed right now — a re-entry is a
    /// layout cycle between two sets, which has no finite answer.
    open_set_relayout: std.AutoHashMap(TypeId, void),
    /// Sets with a GENERIC member DECLARATION. The template has no layout; each
    /// instantiation the program spells is another member, so such a set's layout
    /// stays open past the declaration pass.
    open_set_generic_members: std.AutoHashMap(*const ast.OpenSetDecl, void),
    /// Generic members whose head has not reached a set yet. A template is built
    /// while the declarations are still being scanned, so the set it names may not
    /// be registered — the note waits here and is answered when it is, or reported
    /// when the declarations are done and it still reaches nothing.
    open_set_generic_pending: std.ArrayList(lower_open_set.PendingGenericMember),
    /// The member tags each set's freeze assigned, in the set's own space.
    open_set_tags: std.AutoHashMap(mod_mod.Module.OpenSetMember, i64),
    /// Each set's `tag → member Type` table global, written at the freeze.
    open_set_tables: std.AutoHashMap(TypeId, inst_mod.GlobalId),
    /// The immutable array global each folded slice of an array literal
    /// points at, one per array type and value.
    static_arrays: lower_comptime.StaticArrays,
    /// The mutable global whose initializer is being folded or built. A slice
    /// of an array literal there points at writable storage of its own.
    global_initializer: ?*const ast.VarDecl = null,
    /// Whether the node being lowered is a literal part of a constant's value
    /// or of a global's built initializer: reached from it through struct and
    /// array literals alone. A slice of an array literal of compile-time
    /// constants there points at a static array.
    static_literal: bool = false,
    /// Whether the constant being folded is a static initializer's: a global's
    /// or a context default's. `context` there is the default context.
    static_initializer: bool = false,
    /// The context defaults being folded, innermost first: one that reads
    /// itself through `context` is refused.
    context_default_frame: ?*const ConstValueFrame = null,
    /// Each context field's default as it folded, by its expression: null for
    /// one that does not fold.
    context_defaults: std.AutoHashMapUnmanaged(*const Node, ?inst_mod.ConstantValue) = .empty,
    /// The functions a static initializer names by address; Pass 2c lowers
    /// their bodies.
    static_fn_refs: std.ArrayList(StaticFnRef) = .empty,
    /// Whether the default context is emitted. Until then a global
    /// initializer's read of `context` does not fold and sets `context_wait`.
    context_settled: bool = false,
    /// What the global initializer being folded had reported at its first
    /// read of `context` before the default context is emitted. What it
    /// reports from there on is dropped, and it folds again after the emission.
    context_wait: ?ReportMark = null,
    /// The globals whose initializer waits for the default context, or for a
    /// type the scan does not give, in the scan's order, each with the lexical
    /// context it folds in.
    context_readers: std.AutoArrayHashMapUnmanaged(*const ast.VarDecl, LexicalContext) = .empty,
    /// Each declaration list whose expression constants were typed before the
    /// default context is emitted: a global typed after it types them again.
    refreshed_constants: std.ArrayListUnmanaged([]const *const Node) = .empty,
    /// The structs holding a `name := value;` field whose default had no type
    /// where the layout was built, in the order they were first built.
    untyped_field_structs: std.AutoArrayHashMapUnmanaged(TypeId, lower_nominal.UntypedFields) = .empty,
    /// Whether the scan is over, the context assembled and the globals
    /// typed: from there a default with no type is refused where its struct's
    /// layout is built.
    field_types_settled: bool = false,
    /// Whether a `name := value;` field was refused a type during the scan:
    /// nothing typed from it stands, so the lowering halts after the scan.
    untyped_field_refused: bool = false,
    /// The fields the scan left with no type and nothing of their own to
    /// explain it.
    unexplained_fields: std.ArrayListUnmanaged(lower_nominal.UnexplainedField) = .empty,
    /// The `@Init` target each synthesized formation write fills, keyed by the
    /// write's own statement node. The write is `dest.* = <source>` in a thunk
    /// body, and it is the only store the language decides as FORMATION: what
    /// cannot become that target is refused in those terms rather than as a store
    /// the program wrote. No node the program authored is ever a key.
    init_formation_writes: std.AutoHashMapUnmanaged(*const Node, TypeId) = .empty,
    /// Bumped by every member admission. The convergence fixpoint compares it
    /// across a round: a set that grew is a round that changed something.
    open_set_epoch: u32 = 0,
    /// True once the declaration pass has admitted every member it can see. From
    /// there only a generic member's instantiation can still grow a set.
    open_set_decls_admitted: bool = false,
    /// Where each (set, required method)'s routine sits in `open_set_pending` —
    /// an index, so the declared routine and its pending body can never diverge.
    open_set_dispatch: std.AutoHashMap(lower_open_set.MethodKey, usize),
    /// Declared routines awaiting their body, in declaration order.
    open_set_pending: std.ArrayList(lower_open_set.PendingDispatch) = .empty,
    /// The member's own implementation each arm calls.
    open_set_arms: std.AutoHashMap(lower_open_set.ArmKey, inst_mod.FuncId),
    /// `@BuildBlock` formation sites, in mint order; a per-site implementor type
    /// carries its one-based index as its nominal id.
    block_sites: std.ArrayList(lower_build_block.Site) = .empty,
    /// The site id minted for a source block within a lowered function, so two
    /// monomorphizations of one enclosing generic function keep separate capture
    /// envs while sharing their indexed `@SourceSite` (§4.2).
    block_site_ids: std.AutoHashMapUnmanaged(lower_build_block.SiteKey, u32) = .empty,
    /// Active build replays, innermost last (spec §7.3). A standalone expression
    /// statement is offered to the top scope's sink; an empty stack means no
    /// interception at all.
    build_scopes: std.ArrayList(lower_build_block.Scope) = .empty,
    /// `@Init` formation sites, in mint order; a per-site implementor type
    /// carries its one-based index (`TypeInfo.ClosureInfo.init_site`).
    init_sites: std.ArrayList(lower_init_plan.Site) = .empty,
    /// The site id minted for a source expression, so two monomorphizations of
    /// one enclosing generic function form at the SAME site (§4.2).
    init_site_ids: std.AutoHashMapUnmanaged(*const Node, u32) = .empty,
    /// Callee identifiers the destination-first re-spell minted. A dot-call on a
    /// `ufcs` function is reachable on any receiver, so the ordinary-call
    /// visibility gate must not fire on the spelling that replaces it.
    respelled_ufcs_callees: std.AutoHashMapUnmanaged(*const Node, void) = .empty,
    target_type: ?TypeId = null, // target type for struct/enum literals without explicit names
    /// The slot the struct literal or `@default` being lowered initializes,
    /// as a variable's initializer or a field of a literal built in place.
    /// The expression it names takes it before lowering anything else.
    target_slot: ?TargetSlot = null,
    /// The storage the last struct literal built in storage of its own
    /// allocated, beside the value it loaded from there: an unannotated
    /// variable whose initializer is that value takes the storage as its slot.
    literal_storage: ?LiteralStorage = null,
    /// Synthetic call-default roots keyed by node identity. Unlike caller-owned
    /// comptime substitutions (which also carry `Node.source_file`), a declared
    /// default has lexical/module authority at the function declaration and must
    /// not capture a same-named local from the call site. `inferExprType` and
    /// `lowerExpr` temporarily hide the caller scope for these roots while the
    /// node's source pin remains active through all recursive children.
    authored_call_defaults: std.AutoHashMap(*const Node, AuthoredDefault),
    /// The generic-instantiation call-site chain active while a monomorphized
    /// body lowers (outermost first). A `@error` that survives comptime
    /// pruning inside a mono anchors its diagnostic at the OUTERMOST site —
    /// the user call that forced the instantiation — instead of the
    /// library-internal directive line (the "comptime panic" anchor problem).
    mono_sites: std.ArrayList(DefaultCallSite),
    active_default_call_site: ?DefaultCallSite = null,
    // Count of diagnostics emitted by the annotated-store assignability guard
    // (`checkAssignable` / the named-return-default guard). Lets the
    // guard skip when ANY OTHER error already exists (`errorCount() > this`) —
    // suppressing cascades onto a pre-lowering error (an unknown annotation
    // type) or a failed initializer, while still reporting multiple INDEPENDENT
    // mismatches (each of those is one of the guard's OWN errors, not external).
    assignability_error_count: usize = 0,
    lowered_functions: std.StringHashMap(void), // tracks which functions have been fully lowered
    /// The IR function each declaration owns. One declaration is one function:
    /// two same-spelled declarations hold distinct entries, and every name that
    /// selects a declaration reaches its function through here.
    fn_decl_fids: std.AutoHashMap(imports_mod.DeclId, FuncId),
    /// Runtime binding name → the resolved function, once per compilation.
    runtime_binding_fids: std.StringHashMap(FuncId),
    /// Identity map for mutable top-level globals. The name/source indexes are
    /// compatibility and visibility views; a qualified namespace selection
    /// already carries the exact `*VarDecl`, so reads/writes/address-taking
    /// must recover the slot from that identity instead of reselecting a
    /// same-spelled process-global entry.
    global_decl_infos: std.AutoHashMap(*const ast.VarDecl, GlobalInfo),
    /// Globals whose initializer holds a part no constant holds — a default
    /// an `impl Default` sets, which runs code, a variant with a payload, or a
    /// union literal — and a run initializer evaluates.
    evaluated_globals: std.AutoHashMapUnmanaged(*const ast.VarDecl, void) = .empty,
    /// Array constants whose initializer holds such a part, by the global a
    /// builder evaluates it into.
    evaluated_constants: std.AutoHashMapUnmanaged(*const ast.ConstDecl, inst_mod.GlobalId) = .empty,
    /// The first declaration placed in each `@section`, by section name.
    section_claims: std.StringHashMapUnmanaged(lower_decl.SectionClaim) = .empty,
    /// The declaration that exports each symbol, by symbol.
    export_claims: std.StringHashMapUnmanaged(lower_decl.ExportClaim) = .empty,
    /// The first `@extern` that imports each symbol, by symbol.
    import_claims: std.StringHashMapUnmanaged(lower_decl.ImportClaim) = .empty,
    /// Set while a global's initializer is folded with each part no constant
    /// holds standing in as a zero value; `reached` records one.
    unfoldable_probe: ?UnfoldableProbe = null,
    /// FuncId-keyed lowered tracking — the identity twin of `lowered_functions`
    /// (which keys by name). A shadowed same-name author shares the winner's name
    /// but not its FuncId, so name-keyed tracking can't tell them apart; this
    /// records which specific FuncIds have had a real body lowered.
    lowered_fids: std.AutoHashMap(FuncId, void),
    /// Functions declared while a fold waited, whose signatures are resolved
    /// again at their next declaration once nothing waits, or when expansion
    /// ends.
    speculative_signatures: std.AutoHashMap(FuncId, *const ast.FnDecl),
    local_fn_counter: u32 = 0, // unique counter for mangling local function names
    /// Per-declaration nominal identity bookkeeping. The FIRST author to
    /// register a given top-level type NAME keeps `nominal_id = 0` (structural);
    /// a later registration of the same name from a DIFFERENT environment or
    /// source is a same-name SHADOW and gets a fresh id from `next_nominal_id`,
    /// so the two authors intern to DISTINCT TypeIds. `nominal_name_authors`
    /// records each name's first author to make that decision.
    nominal_name_authors: std.AutoHashMap(types.StringId, NominalAuthor),
    /// Each generic function named as a value, by its template type, by its
    /// declaration, and by the alias a comptime argument carries
    /// (`lower/template.zig`).
    templates: std.AutoHashMap(TypeId, lower_template.Template),
    template_types: std.AutoHashMap(*const ast.FnDecl, TypeId),
    local_templates: std.StringHashMapUnmanaged(*lower_template.Local) = .empty,
    template_aliases: std.StringHashMap(TypeId),
    next_nominal_id: u32 = 0,
    /// Printable declaration-name disambiguators.
    decl_identity_first: std.StringHashMap(*const anyopaque),
    decl_identity_ids: std.AutoHashMap(*const anyopaque, u32),
    next_decl_identity: u32 = 0,
    struct_instances: instances.Cache(TypeId),
    type_function_instances: instances.Cache(TypeId),
    /// A type-function instance's key, by the TypeId it mints under its instance
    /// name; an aliased or structural (`return T`) result is absent.
    type_function_mints: std.AutoHashMap(TypeId, instances.Key),
    specializations: std.ArrayList(lower_generic.Specialization) = .empty,
    function_instances: instances.Cache(FuncId),
    pack_instances: instances.Cache(FuncId),
    protocol_instances: instances.Cache(TypeId),
    protocol_instance_names: instances.Cache([]const u8),
    instance_names: std.StringHashMap(void),
    /// Nominal plain-struct TypeId → the declaration that authored its layout.
    /// Same-display-name structs already receive distinct TypeIds; retaining the
    /// author here lets method dispatch select the body from that identity rather
    /// than from the global last-wins `fn_ast_map["Struct.method"]` entry.
    plain_struct_authors: std.AutoHashMap(TypeId, PlainStructAuthor),
    pending_struct_layouts: std.AutoHashMap(TypeId, PendingStructLayout),
    /// Explicit nullary-protocol impl methods, addressed by protocol + nominal
    /// concrete TypeId + method. The `Type.method` AST map cannot distinguish
    /// same-display-name types.
    protocol_impl_methods: std.AutoHashMap(ProtocolImplMethodKey, ProtocolImplMethod),
    /// Explicit nullary-protocol impl declarations, including empty/partial
    /// impl bodies. Keeping the pair separate from its methods lets a declared
    /// impl adopt an exact method already owned by the same concrete TypeId
    /// without turning protocol conformance structural or scan-order dependent.
    protocol_impl_decls: std.AutoHashMap(ProtocolConcreteKey, void),
    /// Every declared impl site of a concrete `(protocol, type)` pair, so
    /// import-scoped coherence (§3) can refuse a second impl of the pair in the
    /// module that already declared one. Cross-module overlaps stay legal here
    /// and are decided at a use site that sees both.
    protocol_impl_sites: std.AutoHashMap(ProtocolConcreteKey, std.ArrayList(lower_protocol.ImplSite)),
    /// One tag-indexed conformance table per contract a RUNTIME question
    /// reached: an interface's `(typeId, Q) → vtable-or-null`, a constraint's
    /// conformer bits. Minted on first read, filled when the impls are final.
    conformance_tables: std.AutoArrayHashMapUnmanaged(TypeId, inst_mod.GlobalId) = .empty,
    /// The `Default` constraint `std/core.sx` declares, once looked up: null
    /// inside when the program holds no such declaration.
    default_constraint: ??TypeId = null,
    /// Exact receiver type recorded when a nullary-protocol impl method is
    /// declared. Synthesized default methods are authored in the protocol's
    /// module, where re-resolving their synthetic `self: *Target` annotation
    /// can select the wrong same-display-name target; body lowering must reuse
    /// the already-resolved parameter type from the concrete impl declaration.
    protocol_impl_receiver_types: std.AutoHashMap(*const ast.FnDecl, TypeId),
    /// Non-null only while a synthesized protocol-default function body is the
    /// body currently being lowered. See `protocolDefaultDispatchDomain` and
    /// `lowerFunctionBodyInto`; this is deliberately lowering context, not a
    /// global method-precedence rule.
    protocol_default_dispatch: ?ProtocolDefaultDispatchDomain,
    /// Impl declarations successfully registered by identity. The scan retries
    /// only absent entries after forward aliases settle, preserving ordinary
    /// declaration order while making forward protocol aliases deterministic.
    registered_protocol_impls: std.AutoHashMap(*const ast.ImplBlock, void),
    /// Protocol declarations already materialized. Qualified alias resolution
    /// may need to materialize a terminal protocol before declaration-order
    /// scanning reaches it so earlier ABI consumers see the canonical layout.
    /// The normal scan consults the same guard and therefore remains exactly-
    /// once even for forward/import-after-alias source order (issue 0323).
    registered_protocol_decls: std.AutoHashMap(*const ast.ProtocolDecl, void),
    /// Runtime protocol metadata keyed by the exact protocol TypeId. The name
    /// maps serve parameterized-template discovery and source-less unit hosts,
    /// but runtime ABI/dispatch never round-trips a nominal protocol through
    /// its display name.
    protocol_info_by_type: std.AutoHashMap(TypeId, program_index_mod.ProtocolDeclInfo),
    protocol_ast_by_type: std.AutoHashMap(TypeId, *const ast.ProtocolDecl),
    program_index: ProgramIndex,
    current_source_file: ?[]const u8 = null,
    current_environment: ?imports_mod.EnvironmentId = null,
    current_lexical_block: ?imports_mod.LexicalBlockId = null,
    current_lookup_order: ?@import("../name_lookup.zig").Order = null,
    type_view: TypeView = .{},
    /// Uncached nested bodies remain part of the active constant expansion.
    module_const_frame: ?*const ConstFoldFrame = null,
    untyped_const_frame: ?*const ConstValueFrame = null,
    struct_const_type_frame: ?*const ConstValueFrame = null,
    struct_const_frame: ?*const ConstValueFrame = null,
    // Implicit Context parameter machinery. When the program imports
    // `std.sx` (and therefore declares `Context :: struct {...}`), every
    // default-conv sx function gains a synthetic `__sx_ctx: *void` param
    // at slot 0, and `current_ctx_ref` is bound to that param on each
    // function-body entry. `lowerCall` / `call_indirect` prepend this ref
    // to the args of every sx-to-sx call. push Context{...} rebinds it
    // to a stack-allocated Context for the lexical body. See
    // `~/.claude/plans/lets-see-options-for-merry-dijkstra.md`.
    implicit_ctx_enabled: bool = false,
    current_ctx_ref: Ref = Ref.none,
    sel_register_name_fid: ?FuncId = null, // lazily-declared `sel_registerName` extern (non-literal selector fallback)
    jni_env_stack: std.ArrayList(Ref) = std.ArrayList(Ref).empty, // lexical `context.jni(env)` Ref stack — top is current scope's env for omitted-env `@JniCall`
    jni_env_stack_base: usize = 0, // index above which the currently-lowering fn's `context.jni` scopes live; outer-fn Refs aren't valid in this fn's instruction stream
    jni_env_tl_get_fid: ?FuncId = null, // extern `sx_jni_env_tl_get` (from library/vendors/sx_jni_runtime/sx_jni_env_tl.c)
    jni_env_tl_set_fid: ?FuncId = null, // extern `sx_jni_env_tl_set`
    needs_jni_env_tl_runtime: bool = false, // set when lowering touches the JNI env TL; signals Compilation to auto-link the runtime .c
    trace_push_fid: ?FuncId = null, // extern `sx_trace_push` (from library/vendors/sx_trace_runtime/sx_trace.c)
    trace_clear_fid: ?FuncId = null, // extern `sx_trace_clear`
    needs_trace_runtime: bool = false, // set when lowering emits a trace push/clear; signals Compilation to auto-link sx_trace.c
    /// Canonical file paths whose `@test(...)` declarations should be compiled
    /// when `target_config.is_test` is true.
    test_target_files: []const []const u8 = &.{},
    /// File path → source bytes (from Compilation), used to compute line numbers for `@test(...)`.
    import_sources: ?*const std.StringHashMap([:0]const u8) = null,
    /// Active `@test(...)` declarations collected during Pass 0a in test mode.
    collected_tests: std.ArrayList(CollectedTest) = .empty,
    /// Global backing `@tests() -> []@TestEntry`, lazily reserved and populated by `lowerTests`.
    test_entries_slice_gid: ?inst_mod.GlobalId = null,
    test_entry_slice_ty: ?TypeId = null,
    marked_error_expr: ?struct { node: *const Node, pure_only: bool } = null,
    /// A written lambda literal's env struct, interned once for the typer and
    /// the lowering alike, keyed by the literal.
    lambda_env_types: std.AutoHashMap(LambdaKey, TypeId),
    /// The body an initializer recipe's function forms its literals for.
    init_recipe_owners: std.AutoHashMap(FuncId, LambdaOwner),
    /// Each function instance a literal is formed in, numbered for `LambdaOwner`.
    instance_owners: instances.Cache(u32),
    /// The instance whose body, its lambdas' bodies included, is being typed or
    /// lowered; null outside any function instance.
    forming_instance: ?u32 = null,
    /// The inline call of a comptime function being typed or lowered.
    inline_call: ?lower_returns.InlineCall = null,
    /// The literal each such env type was named for.
    env_lambdas: std.AutoHashMap(TypeId, EnvLambda),
    /// The callable signature each such literal was formed against, which a
    /// function materialized from its env type types its parameters from.
    env_lambda_sigs: std.AutoHashMap(TypeId, lower_closure.CallableSig),
    /// The env types whose functions are being materialized on demand. A
    /// lambda that another one's lowering reaches materializes too; only the
    /// same env type again is refused.
    materializing_lambdas: std.AutoHashMap(TypeId, void),
    current_runtime_class: ?*const ast.RuntimeClassDecl = null, // set while lowering a `main = true` (or any sx-defined `@JniClass`) bodied method — `super.method(args)` dispatch resolves the parent class against this fcd's `extends =`
    current_runtime_method: ?ast.RuntimeMethodDecl = null, // the specific method whose body is being lowered; `super.<same_name>(...)` reuses its signature
    current_fn_decl: ?*const ast.FnDecl = null, // the declaration whose body is being lowered; `@vaStart` reads its `...` tail from it
    /// The declaration whose return binders name types in the body being
    /// lowered: a `match` on one of them selects its arm at lower time.
    return_binder_decl: ?*const ast.FnDecl = null,
    /// The binders of `return_binder_decl`'s return that the body's bindings
    /// bind from its answer: they stay open to the return routine.
    return_binder_names: []const []const u8 = &.{},
    /// The declaration whose return the body walk is inferring: a type
    /// position in it that names an open binder of that return has no type
    /// until the return is answered.
    inferring_decl: ?*const ast.FnDecl = null,
    /// The first such position the walk met: the report when no value the
    /// body hands back types the return.
    open_binder_use: ?*const ast.Node = null,
    /// A RETURN-position callable binder (`-> $F/(i64) -> i64`) no call binds,
    /// while its body lowers: each value the body hands back types under the
    /// bound's signature.
    pending_callable_return: ?*const ast.Node = null,
    /// The return routine's answer for that binder. Every exit answers to it: a
    /// body returns one type.
    fixed_callable_ret: ?TypeId = null,
    /// Parameter and return types an unannotated `|x|` reads when the expected
    /// type is a callable binder. The argument's type is its own shape; this is
    /// only the bound's signature.
    lambda_sig_target: ?lower_closure.CallableSig = null,
    type_bindings: ?std.StringHashMap(TypeId) = null, // generic type param bindings ($T → concrete TypeId)
    current_match_tags: ?[]const u64 = null, // type tags for current match arm (for runtime dispatch)
    /// Flow-sensitive narrowing. The set of local BINDINGS currently PROVEN
    /// present (`?T` known to carry a value) by a `!= null` guard / branch.
    /// Region-scoped: what a region narrows ends with the region, while an
    /// assignment's kill outlives it; the if-then branch narrows on
    /// `!= null`, and a divergent `== null` guard narrows the rest of the
    /// enclosing block.
    /// Consulted at the implicit `?T → concrete` unwrap (`coerceMode`):
    /// a non-narrowed unwrap is REJECTED instead of silently yielding the zero
    /// payload of a null optional.
    /// A call's arguments evaluate in an unspecified order, so a proof made
    /// inside one argument does not reach that call's other arguments.
    narrowed: std.AutoHashMap(BindingId, []const []const CallArgument) = undefined,
    /// Optional bindings whose address has been taken. A write through that
    /// address can clear one, so its proof ends at every call, every store to
    /// anything but a bare name, and every loop header.
    exposed: std.AutoHashMapUnmanaged(BindingId, void) = .empty,
    /// The proofs of an `and` / `or` left operand that lowering its right
    /// operand ended, by operator node.
    rhs_ended: std.AutoHashMapUnmanaged(*const Node, []const BindingId) = .empty,
    /// The calls being lowered, innermost last.
    open_calls: std.ArrayList(OpenCall) = .empty,
    /// The arguments of `open_calls` the lowering stands in.
    argument_path: std.ArrayList(CallArgument) = .empty,
    next_call: u32 = 0,
    /// Dedupe for the "nested fn references enclosing local"
    /// diagnostic, keyed `"<fn-index>:<name>"`. The boundary guard fires at
    /// EVERY resolution layer (identifier read, getExprAlloca fast path,
    /// lvalue helper, call dispatch); a single bad reference would otherwise
    /// report the same error two or three times as the speculative fast path
    /// diagnoses and its null-fallback re-lowers through the guarded
    /// identifier machinery. First site wins; later sites stay silent-but-
    /// poisoned (they still return a poison, and hasErrors() aborts).
    diag_enclosing_seen: std.StringHashMap(void) = undefined,
    /// Dedupe for the const-alias-cycle diagnostic, keyed by the identity of
    /// the cycle's head declaration: `followAliasChain` is probed
    /// speculatively from several resolution layers and from EACH member
    /// decl's registration, all of which close the same loop.
    alias_cycle_diagnosed: std.AutoHashMap(usize, void) = undefined,
    resolving_type_aliases: std.AutoHashMap(imports_mod.DeclId, void),
    /// Every name a `@run` constant declares: a global lookup of one selects its
    /// author, so compile-time code can read the constant before pass 2.
    comptime_global_names: std.StringHashMap(void),
    lowering_comptime_globals: std.AutoHashMap(imports_mod.DeclId, void),
    /// The SSA `Ref`s produced by lowering a narrowed identifier — the bridge
    /// from name-keyed narrowing to the Ref-keyed `coerceMode` unwrap gate.
    /// Cleared per function body (the `Ref` space is per-function).
    narrowed_refs: std.AutoHashMap(Ref, usize) = undefined,
    /// The `Ref`s loaded from a `:=` local bound to a literal, for the `::`
    /// fix-it where one reaches a terminated destination. Per function body.
    literal_local_refs: std.AutoHashMap(Ref, LiteralLocal) = undefined,
    /// Terminator refusals whose `::` fix-it waits for the end of lowering,
    /// when every write of the local has been seen.
    literal_local_helps: std.ArrayList(lower_coerce.LiteralLocalHelp) = .empty,
    written_bindings: std.AutoHashMapUnmanaged(BindingId, void) = .empty,
    force_block_value: bool = false, // set by lowerDemandedBody for a demand that wants a value, to extract if-else values
    // Set while lowering a NAMED multi-return function body (`-> (x: A, y: B)`):
    // the slot names (1:1 with the return tuple's fields; a trailing "!" marks
    // the failable error slot). The slots are bound as in-scope assignable locals;
    // at end-of-body with no explicit `return`, `lowerFunctionBody` synthesizes the
    // implicit return from them (must-set rule: an unset, undefaulted slot errors).
    named_return_names: ?[]const []const u8 = null,
    // Per-slot default exprs (1:1 with the return tuple's fields; null where the
    // slot has none). A defaulted named-return slot is seeded with its default
    // and exempt from the must-set rule.
    named_return_defaults: ?[]const ?*const ast.Node = null,
    in_lambda_body: bool = false, // true while lowering a closure-literal body; sharpens the `raise`-not-failable diagnostic (tell the user to annotate `-> (T, !)`)
    defer_stack: std.ArrayList(DeferEntry) = std.ArrayList(DeferEntry).empty, // block-scoped `defer` bodies, in declaration order
    func_defer_base: usize = 0, // defer stack base for current function (lowerReturn drains to this)
    deferred_type_fns: std.ArrayList([]const u8) = std.ArrayList([]const u8).empty, // functions deferred until all types registered
    processing_deferred: bool = false, // true when processing deferred functions (prevents re-deferral)
    /// Set once `assembleContext` has extended the registered Context struct
    /// (possibly EARLY, from a scan-time type-fn eval; the assembly is
    /// reconciling, so this only gates default-context emission).
    context_assembled: bool = false,
    /// Declarations already registered by a scan.
    scanned_decls: std.AutoHashMap(*const Node, void),
    /// Declarations a driver-time scan left to a later scan, each with the name
    /// it waits on that an undecided group can still declare.
    held_decls: std.AutoHashMap(imports_mod.DeclId, []const u8),
    /// Namespace lists scanned, settled by the module front, and reserved by
    /// the layout and error-set passes that run ahead of each scan.
    scanned_namespaces: ast.DeclLists,
    /// How many namespace scans the running scan is inside.
    namespace_scan_depth: u32 = 0,
    /// Canonical paths of enclosing namespace-owner sources currently being
    /// scanned, refcounted per frame.
    active_scan_sources: std.StringHashMap(u32),
    /// True while scanning a namespace whose target module reaches an active
    /// enclosing scan.
    in_cyclic_namespace: bool = false,
    /// Declarations from nested namespace scans whose globals initialize once
    /// the outermost scan registers its own globals.
    namespace_globals: std.ArrayListUnmanaged(*const Node) = .empty,
    /// Declarations from cyclic namespace scans finished once their enclosing
    /// non-cyclic scan completes primary registration.
    deferred_namespace_decls: std.ArrayListUnmanaged(*const Node) = .empty,
    settled_namespaces: ast.DeclLists,
    settled_decls: std.AutoHashMap(*const Node, void),
    layout_reserved_namespaces: ast.DeclLists,
    layout_reserved_decls: std.AutoHashMap(*const Node, void),
    error_set_reserved_namespaces: ast.DeclLists,
    error_set_reserved_decls: std.AutoHashMap(*const Node, void),
    /// Types already verified to carry no invalid C-variadic cursor signatures.
    clean_cursor_signatures: std.AutoHashMap(TypeId, void),
    clean_cursor_signatures_rev: u64 = 0,
    /// Namespace nodes whose runtime classes are registered.
    runtime_class_namespaces: std.AutoHashMap(*const ast.NamespaceDecl, void),
    /// Runtime-class sx name → the opaque type it denotes, shared by every
    /// extern view of the name.
    runtime_class_type_by_name: std.StringHashMap(TypeId),
    /// Set when a Context STRUCTURAL error was diagnosed (field-name collision,
    /// missing default, unresolvable field type). Such an error poisons
    /// every downstream `context.field` access — `lowerRoot` halts after
    /// assembly so the primary diagnostics stand alone instead of cascading
    /// a field-not-found per use site.
    context_structural_error: bool = false,
    /// Names declared as a BLOCK-LOCAL type (a `Foo :: struct/enum/union/error`
    /// or bare type-decl statement inside a fn / init body), keyed by the DECLARING
    /// source. A local type registers into the global type table and CLOBBERS a
    /// same-name top-level entry (`registerStructDecl`'s `findByName … orelse intern`
    /// + `updatePreservingKey`), so after it lowers the name IS the local type
    /// program-wide (single-author). The source-aware bare-TYPE gate consults
    /// this so a legitimately block-local type resolves in ITS OWN source (never
    /// mistaken for a namespaced-only leak, even when a namespaced-only import authors
    /// a same-name top-level type). It is keyed by source because a local is
    /// visible ONLY within the source that declares it: an imported template's field
    /// resolution (run in the template's source context) must NOT bind a
    /// name the CALLER declared block-local.
    local_type_names: std.StringHashMap(std.StringHashMap(void)),
    /// Functions and structs declared inside a function body, methods of such
    /// structs included.
    body_local_fns: std.AutoHashMap(*const ast.FnDecl, void),
    /// The innermost body whose return is being inferred.
    inferring_returns: ?*lower_returns.Frame = null,
    /// Settled inferred returns, by declaration and the substitution in force.
    inferred_returns: instances.Cache(lower_returns.Inferred),
    /// Declared functions whose return the routine settles once every
    /// declaration, global type and source site is registered.
    unsettled_returns: std.ArrayList(UnsettledReturn) = .empty,
    /// Later views of a C symbol that share its first registration while the
    /// return of one of the two is not settled. Pass 1h compares the returns.
    unsettled_views: std.ArrayList(UnsettledReturn) = .empty,
    /// Every queued declaration's return has been settled; a declaration made
    /// later infers at once.
    returns_settled: bool = false,
    /// A body-local function's mangled name → the type bindings and the
    /// compile-time integers in force where that lowering of its enclosing body
    /// declares it. Each lowering of a generic body declares its functions
    /// under names of its own.
    local_fn_bindings: std.StringHashMap(DeclSubstitution.Instance),
    /// A body-local function → the name of the function each body declaring it
    /// declares under each set of type bindings, alike when its return is
    /// inferred and when it lowers.
    local_fn_names: std.HashMap(LocalFnSite, []const u8, LocalFnSite.Context, std.hash_map.default_max_load_percentage),
    body_local_structs: std.AutoHashMap(*const ast.StructDecl, DeclSubstitution.Instance),
    /// A body-local type declaration → the body that declares it first, typed
    /// or lowered, which declares its type from the written node.
    local_type_owners: std.AutoHashMap(*const Node, LambdaOwner),
    /// A body-local type declaration declared by another body → the copy of it
    /// that body declares its type from.
    local_type_copies: std.AutoHashMap(LocalTypeSite, *const Node),
    /// A body-local declaration, or a node lowered away from where it is
    /// written → the local types in view there.
    writer_types: std.AutoHashMap(*const anyopaque, ?*const LocalTypes),
    /// Anonymous struct with field defaults → the local types in view where it
    /// is first resolved, which its defaults see.
    anon_default_views: std.AutoHashMap(TypeId, ?*const LocalTypes),
    /// The types with defaults written inside a function body, among those
    /// no declaration table holds: anonymous and inline structs, and enums.
    body_written: std.AutoHashMap(TypeId, void),
    /// Construction-handle defaults follow the flattened layout; spread fields have none.
    struct_defaults_by_tid: std.AutoHashMap(TypeId, []const ?*const Node),
    /// Enum → the payload default each variant writes (`expr` or `---`), null
    /// where it writes none.
    variant_defaults_by_tid: std.AutoHashMap(TypeId, []const ?*const Node),
    /// A type-function enum instance → the bindings it was instantiated
    /// under, which its payload defaults lower under.
    enum_instance_bindings: std.AutoHashMap(TypeId, DeclSubstitution.Instance),
    /// (concrete TypeId, const name) → struct-level constant. TypeId-keyed
    /// twin of `struct_const_map`: the `"Struct.CONST"` string key is
    /// last-wins across same-name authors. When the head type
    /// has a tracked author, this map is AUTHORITATIVE — a miss means the
    /// selected struct has no such constant, never "try the global name".
    struct_const_by_tid: std.AutoHashMap(StructConstTidKey, StructConstInfo),
    struct_instance_bindings: std.StringHashMap(InstanceBindings), // mangled struct name → its parameter bindings
    struct_instance_template: std.StringHashMap([]const u8), // mangled struct name → template name
    struct_instance_author: std.StringHashMap(*const ast.StructDecl), // mangled struct name → authoring StructDecl (CP-2: body-author ≡ layout-author)
    comptime_value_bindings: ?std.StringHashMap(BoundInteger) = null, // comptime value bindings ($N → integer value: int / enum-tag / payload enum-tag)
    /// The range cursors of the `inline for` bodies being lowered. A separately
    /// lowered declaration starts with none.
    range_cursor: ?*const RangeCursor = null,
    /// Comptime value params bound to a NON-scalar materialized value (a
    /// payload enum literal, a struct/array aggregate). Keyed by param name →
    /// the IR `Ref` of the materialized value (an `enum_init(tag, payload)` for
    /// a payload enum, an aggregate const for a struct/array). The companion to
    /// `comptime_value_bindings`: that map carries the comptime-readable
    /// scalar (the variant TAG for a payload enum, so `comptimeIntNamed` keeps
    /// returning it); this map carries the full value Ref so a lowering-time
    /// consumer can read the whole bound value (`comptimeValueRefNamed`).
    comptime_value_ref_bindings: ?std.StringHashMap(Ref) = null,
    protocol_thunk_map: std.AutoHashMap(ProtocolConcreteKey, *lower_protocol.ConcreteVtable),
    protocol_dispatch: std.AutoHashMap(ProtocolKey, *lower_protocol.ProtocolDispatch),
    protocol_vtable_type_map: std.StringHashMap(TypeId), // protocol name → vtable struct TypeId
    protocol_vtable_type_by_type: std.AutoHashMap(TypeId, TypeId),
    protocol_vtable_global_map: std.AutoHashMap(ProtocolConcreteKey, inst_mod.GlobalId),
    /// The one worklist every expansion driver registers on and is drained by
    /// (lower/worklist.zig). Its unretired contributions are what finality —
    /// `setFinal`, a namespace's member surface — reads before publishing.
    expansion: lower_worklist.Worklist,
    /// What had been reported when the current fold first waited.
    speculation: ReportMark = .{},
    /// Which comptime phase the wrapper body being lowered belongs to, or null
    /// outside every comptime body (§7.9's phase law). An EXPANSION-driving
    /// body runs during lowering, so it reads the sets as they stand and can
    /// carry no answer to finality. An ORDINARY `@run` runs after convergence
    /// and sees the final sets.
    comptime_phase: ?lower_comptime.ComptimePhase = null,
    param_impl_map: std.StringHashMap(std.ArrayList(ParamImplEntry)), // "Proto\x00<arg_mangled>\x00<src_mangled>" → impl entries (parameterised protocols only; the list lets overlap detection see cross-module duplicates)
    /// One materialized instantiation of a parameterized protocol family, by
    /// its protocol TypeId. The base identity name plus the canonical argument
    /// tuple ARE the instantiation's identity: membership, tables, and
    /// diagnostics are keyed per tuple (spec §6.7).
    param_protocol_instances: std.AutoHashMap(TypeId, ParamProtocolInstance),
    /// Pack-variadic impl entries — separate map keyed by `"Proto\x00<arg_mangled>"`
    /// (NO source suffix) so a single impl `Closure(..$args) -> $R` can be
    /// matched against many concrete source shapes. Concrete impls in
    /// `param_impl_map` win when both match (specificity rule).
    param_impl_pack_map: std.StringHashMap(std.ArrayList(PackParamImplEntry)),
    /// Blanket parameterized impls, keyed by protocol NAME only (no argument
    /// tuple, no source). Lookup order is a specificity rule: `param_impl_map`
    /// answers first, and this map is consulted only when no concrete impl
    /// matches — at which point the request's own type arguments and source
    /// instantiation are what bind the impl's binders.
    param_impl_generic_map: std.StringHashMap(std.ArrayList(GenericParamImplEntry)),
    /// Overlaps already reported, so one ambiguous carrier is named once however
    /// many times conformance is asked about it.
    reported_impl_overlaps: std.StringHashMap(void),
    /// Active pack bindings during monomorphisation. Mirrors `type_bindings`
    /// but for variadic pack names: `args → [T1, T2, ...]`. Read by
    /// `resolveTypeWithBindings` on closure_type_expr to substitute
    /// `Closure(..$args) -> $R` into a concrete closure type.
    pack_bindings: ?std.StringHashMap([]const TypeId) = null,
    /// Active when lowering an inlined comptime-call body. `return X;`
    /// inside the body must NOT emit a `ret` into the caller's LLVM
    /// function — instead it stores X into `.slot` (typed `.ret_ty`)
    /// and branches to the join, where the inliner loads the slot
    /// once the body finishes. Without this, a body like
    /// `{ return 42; }` truncates the caller's basic block mid-flight
    /// and trips LLVM's "Terminator found in the middle of a basic
    /// block" verifier.
    inline_return_target: ?InlineExit = null,
    /// The caller's side of the isolated inline call whose body is being
    /// lowered, or null outside one. A pack argument (`args[i]`) is a node of
    /// the call site, so it lowers and types in this frame, not in the body.
    inline_arg_frame: ?*const lower_comptime.InlineArgFrame = null,
    /// The `try { … }` boundary in scope. A `raise` or a failing `try` under
    /// it exits there instead of propagating to the function.
    error_boundary: ?ErrorBoundary = null,
    /// Active pack-arg-node bindings during a comptime call's body lowering.
    /// Maps the pack-param name (e.g. `args`) to the slice of call-site
    /// argument AST nodes. `lowerIndexExpr` (and `inferExprType`) check
    /// this map when the index expression's base is an identifier matching
    /// a pack name AND the index is a comptime int literal — substitutes
    /// with the i-th call arg's lowered value so the static type tracks
    /// the call arg's real type instead of `Any`. The `[]Any` slice path
    /// remains the runtime-indexed fallback for non-literal indices.
    pack_arg_nodes: ?std.StringHashMap([]const *const Node) = null,
    /// Active pack-arity bindings during a pack-fn mono's body lowering.
    /// Maps the pack-param name (e.g. `args`) to N. `lowerFieldAccess`
    /// uses this to resolve `args.len` to a compile-time constant Ref
    /// when no `args` slice is in scope (the mono path doesn't
    /// materialise the slice).
    pack_param_count: ?std.StringHashMap(u32) = null,
    /// Type-only pack binding consulted by `inferExprType` for
    /// `args[<lit>]` (parallel to `pack_arg_nodes` which carries the
    /// AST substitution used at lowering time). Holds the concrete
    /// call-site arg types in declaration order — same data the
    /// mono's pack-param signature uses. Lets generic-`$R` return
    /// inference resolve `args[i]` to the correct concrete type even
    /// before the mono's scope is set up.
    pack_arg_types: ?std.StringHashMap([]const TypeId) = null,
    /// Active during a protocol-pack mono's body lowering: pack-param name →
    /// constraint protocol name (`..$xs/Box` ⇒ `xs` → `"Box"`). Lets
    /// `lowerFieldAccess` enforce the interface-only rule — a member access
    /// `xs[i].<m>` is rejected unless `<m>` is one of the protocol's methods.
    /// Null / absent for the comptime `..$args` pack (no constraint).
    pack_constraint: ?std.StringHashMap([]const u8) = null,
    struct_const_map: std.StringHashMap(StructConstInfo), // "Struct.CONST" → value info
    extern_name_map: std.StringHashMap([]const u8), // sx name → C name for #extern renames
    target_config: ?@import("../target.zig").TargetConfig = null, // compilation target (for inline if)
    comptime_constants: std.StringHashMap(ComptimeValue), // compile-time known constants (e.g. @host)
    /// Module constants bound to a comptime `[N]Type` list (`S :: .[A, B];`).
    /// A type list has no runtime representation — it exists to drive
    /// `inline for` expansion, so it never becomes a global.
    comptime_type_lists: std.StringHashMap([]const TypeId),
    /// `M :: L;` where `L` is a type list. Resolved lazily so declaration
    /// order does not matter.
    comptime_type_list_aliases: std.StringHashMap([]const u8),
    diagnostics: ?*errors.DiagnosticList = null, // error reporting with source locations
    /// The list a pass with `diagnostics` null suppresses (`Mute`). A body
    /// lowered once for every caller, and a type-function instance, report to
    /// it whichever pass reaches them first.
    muted_diagnostics: ?*errors.DiagnosticList = null,
    /// Errors a pass with `diagnostics` null suppressed, counted where a
    /// `poison` follows one.
    muted_errors: usize = 0,
    /// Recovery values of an enclosing function that compile-time evaluations
    /// have read.
    crossed_recoveries: usize = 0,
    /// `(src, dst)` pairs an `Into` conversion is being lowered for: a `convert`
    /// body that re-enters the same pair is refused rather than monomorphized forever.
    convert_reentrancy: std.AutoHashMap(u64, void),
    /// True while lowering `expr as T` — dest is written on the value.
    /// Prefix `xx` uses the slot dest and is an error when implicit already applies.
    xx_is_postfix: bool = false,
    /// Whole-program-converged inferred error sets: a bare-`!` DECLARATION →
    /// its sorted escape-tag ids (literal raises + pure-failable `try` edges,
    /// fix-pointed across the call graph). The identity of an error is where it
    /// is defined, so a caught member resolves against the set at its
    /// declaration rather than against whichever same-name function a spelling
    /// would reach. The shared `!` placeholder TypeId stays empty; this side
    /// map holds the real per-declaration sets.
    inferred_error_sets: std.AutoHashMap(imports_mod.DeclId, []const u32),
    /// Whole-program-converged inferred error sets keyed by closure/function
    /// VALUE-signature shape: every occurrence of
    /// `Closure(<sig>) -> (T, !)` with a structurally identical value-signature
    /// shares one node; each bare-`!` closure literal of that shape unions its
    /// escape tags in. Read by `checkEscapeWidening` when a `try` operand is a
    /// closure/fn-type SLOT call (no static fn name). Key = `closureShapeKey`.
    shape_inferred_sets: std.StringHashMap([]const u32),
    /// The channel a bare-`!` declaration carries: the interned flatten-merge
    /// of the static types its body `try`s / `raise`s, or the DYNAMIC channel
    /// when those escapes name no static member set. Every re-resolution of
    /// that signature reads the entry, so slot exactness and value subset both
    /// compare one TypeId.
    inferred_channels: std.AutoHashMap(imports_mod.DeclId, TypeId),
    /// Qualified names (`Type.method`) of every explicitly-written protocol
    /// impl method. A protocol method may be declared `!` (the error channel
    /// is part of the contract — e.g. `Io.suspendRaw`); a conforming impl
    /// MUST keep the `!` even when its concrete body never raises, so the
    /// "declared `!` but never errors — drop the `!`" warning (a free-fn
    /// linting hint) is a false positive for these. The empty-inferred-set
    /// warning in `error_analysis.zig` skips names in this set.
    impl_method_names: std.StringHashMap(void),

    pub const ComptimeValue = union(enum) {
        int_val: i64,
        bool_val: bool,
        enum_tag: struct { ty: TypeId, tag: u32 },
        /// A `@host` enum field in a program that does not declare the enum it
        /// is a variant of: that enum's NAME and the variant NAME the target
        /// selects. It compares against a variant spelling at comptime and has
        /// no runtime reading — the declaration a runtime read needs is exactly
        /// the one that would have given it a tag.
        target_variant: struct { enum_name: []const u8, variant: []const u8 },
        struct_val: []const Field,

        pub const Field = struct {
            name: []const u8,
            value: ComptimeValue,
        };
    };

    pub const ConstValueFrame = struct { value: *const Node, parent: ?*const ConstValueFrame };

    pub const CollectedTest = struct {
        name: []const u8,
        scope: []const u8,
        file: []const u8,
        line: i32,
        stage: ast.TestStage,
        check_leaks: bool,
        serial: bool,
        skip: ?[]const u8,
        body_fn_name: []const u8,
        body_decl_node: *ast.Node,
        fn_decl: *ast.FnDecl,
    };

    pub fn isTestMode(self: *const Lowering) bool {
        return if (self.target_config) |tc| tc.is_test else false;
    }

    pub fn isTestRunnerFile(self: *const Lowering, file: ?[]const u8) bool {
        const f = file orelse return false;
        for (self.stdlib_paths) |root| {
            const candidate = contracts.candidatePath(self.alloc, root, "modules/test_runner.sx") catch continue;
            if (imports_mod.sameFileIdentity(self.alloc, f, candidate)) return true;
        }
        return false;
    }

    pub fn isTestRunnerFn(self: *const Lowering, fd: *const ast.FnDecl) bool {
        return self.isTestRunnerFile(fd.body.source_file orelse self.current_source_file);
    }

    pub fn isTestTargetFile(self: *const Lowering, file: []const u8) bool {
        if (self.test_target_files.len == 0) return true;
        for (self.test_target_files) |target| {
            if (std.mem.eql(u8, file, target)) return true;
            if (imports_mod.sameFileIdentity(self.alloc, file, target)) return true;
        }
        return false;
    }

    pub fn ensureTestEntriesSliceGlobal(self: *Lowering) ?struct { gid: inst_mod.GlobalId, ty: TypeId } {
        if (self.test_entries_slice_gid) |gid| {
            return .{ .gid = gid, .ty = self.test_entry_slice_ty.? };
        }
        const entry_ty = self.module.types.findByName(self.module.types.internString("@TestEntry")) orelse return null;
        const slice_ty = self.module.types.sliceOf(entry_ty);
        const init_fields = self.alloc.alloc(inst_mod.ConstantValue, 2) catch @panic("out of memory");
        init_fields[0] = .null_val;
        init_fields[1] = .{ .int = 0 };
        const gid = self.module.addGlobal(.{
            .name = self.module.types.internString("__sx_test_entries_slice"),
            .ty = slice_ty,
            .init_val = .{ .aggregate = init_fields },
            .is_const = true,
            .is_extern = false,
        });
        self.test_entries_slice_gid = gid;
        self.test_entry_slice_ty = slice_ty;
        return .{ .gid = gid, .ty = slice_ty };
    }

    pub const collectActiveTests = lower_tests.collectActiveTests;
    pub const lowerTests = lower_tests.lowerTests;

    pub const StructConstInfo = struct {
        value: *const Node,
        ty: ?TypeId, // null if no type annotation (inferred)
        /// The struct declaring the constant; its value lowers under the
        /// struct's member substitution.
        owner: TypeId,
    };

    /// Identity key for a struct-level constant: the declaring struct's
    /// concrete TypeId + the interned const name.
    pub const StructConstTidKey = struct {
        ty: TypeId,
        name: types.StringId,
    };

    /// One impl block for a parameterised protocol (e.g. `impl Into(Block) for Closure() -> void`).
    /// Stored in `param_impl_map` keyed by (protocol_name, target_args_mangled, source_mangled).
    /// `defining_module` enables import-scoped visibility + cross-module duplicate diagnostics.
    pub const ParamImplEntry = struct {
        methods: []const *const ast.FnDecl,
        source_ty: TypeId,
        target_args: []const TypeId,
        defining_module: []const u8,
        span: ast.Span,
        /// The declaration itself. A blanket impl's head and source spell
        /// binders whose resolved TypeIds say nothing about which position
        /// each binder occupies, so matching unifies against the written
        /// shapes.
        block: *const ast.ImplBlock,
    };

    /// A BLANKET parameterized impl: one whose protocol type arguments are the
    /// impl's own binders (`impl Series($T) for Buffer($T)`), so there is no
    /// concrete tuple to key it by. Registered under the protocol NAME alone and
    /// matched at the use site, where the concrete request supplies the binding.
    pub const GenericParamImplEntry = struct {
        methods: []const *const ast.FnDecl,
        /// Protocol type arguments AS WRITTEN.
        arg_nodes: []const *const ast.Node,
        /// For each protocol argument that is a binder, WHERE it sits in the
        /// carrier's argument list; null for a concrete argument. Matching goes
        /// through the position because the impl spells its own binder name and
        /// the template spells another.
        arg_positions: []const ?usize,
        /// The template the source spells (`Buffer` of `Buffer($T)`).
        target_template: []const u8,
        /// The carrier's type arguments AS WRITTEN. A concrete one constrains
        /// which instantiations the impl covers just as much as a binder does.
        target_arg_nodes: []const *const ast.Node,
        defining_module: []const u8,
        span: ast.Span,
        block: *const ast.ImplBlock,
    };

    /// A parameterized protocol instantiation: the family's declaration
    /// identity plus the canonical argument tuple it was instantiated at.
    pub const ParamProtocolInstance = struct {
        base: []const u8,
        args: []const TypeId,
        decl: *const ast.ProtocolDecl,
    };

    /// Where the body of an INLINED comptime callee exits to. Installed for the
    /// whole body and for nothing else, so "a target exists" is exactly "we are
    /// inside an inlined body". The destination is decided once, from the
    /// callee's resolved return type, before any of its CFG is built — a slot
    /// allocated inside a branch would be executed only when that branch runs
    /// (the comptime VM allocates when it reaches the instruction), so a
    /// fallthrough exit would store through a zero address.
    ///
    /// The partition is total, and `slot` exists exactly for `value`:
    ///   - a material value, tuple or error set → `value`
    ///   - a return-position callable binder    → `callable`: the join's one
    ///     parameter, typed by the first exit that hands a value back
    ///   - `void`                               → `unit`
    ///   - a return type that never resolved    → `poison`
    ///   - `noreturn`                           → `diverges`
    pub const InlineExit = struct {
        ret_ty: TypeId,
        dest: union(enum) {
            value: struct { slot: Ref, join: BlockId },
            callable: BlockId,
            unit: BlockId,
            poison: BlockId,
            diverges,
        },
    };

    /// The innermost `try { … }` boundary: where a `raise`, or a `try` whose
    /// operand failed, exits. `fail_bb` takes the error tag as its lone
    /// parameter; `defer_base` is the cleanup floor the boundary owns.
    pub const ErrorBoundary = struct { chan: TypeId, fail_bb: BlockId, defer_base: usize };

    /// Pack-variadic impl entry — `impl Proto(Args...) for Closure(Prefix..., ..$pack) -> $ret`.
    /// Matches any concrete closure source whose first `prefix_len` param types
    /// equal `source_pack_ty`'s fixed prefix; the tail binds to `pack_var_name`
    /// (e.g. "args") and the source's return type binds to `ret_var_name`
    /// (e.g. "R") when the impl's return is generic. `ret_var_name == null`
    /// means the return type is concrete and must match exactly.
    pub const PackParamImplEntry = struct {
        methods: []const *const ast.FnDecl,
        source_pack_ty: TypeId,
        target_args: []const TypeId,
        defining_module: []const u8,
        span: ast.Span,
        pack_var_name: []const u8,
        ret_var_name: ?[]const u8,
    };

    /// A declaration Pass 1h settles, its sx name and the function it is bound to.
    pub const UnsettledReturn = struct { fd: *const ast.FnDecl, fid: FuncId, name: []const u8 };

    /// Caller-state protection for lowering a function body re-entrantly — a
    /// lazily lowered callee, a qualified `ns.fn` alias, or an out-of-line
    /// same-name author. `enter` snapshots the in-progress builder / scope /
    /// flag / pack / jni state and installs a fresh set for the nested body;
    /// `restore` puts the caller's state back. Lowering a callee must be
    /// transparent to the caller's own lowering.
    pub const FnBodyReentry = struct {
        l: *Lowering,
        cursor: Builder.Cursor,
        scope: ?*Scope,
        defer_base: usize,
        force_block_value: bool,
        context: LexicalContext,
        module_const_frame: ?*const ConstFoldFrame,
        struct_const_frame: ?*const ConstValueFrame,
        type_bindings: ?std.StringHashMap(TypeId),
        comptime_value_bindings: ?std.StringHashMap(BoundInteger),
        range_cursor: ?*const RangeCursor,
        target_type: ?TypeId,
        cast_operand: ?CastOperand,
        static_literal: bool,
        static_initializer: bool,
        global_initializer: ?*const ast.VarDecl,
        jni_env_base: usize,
        pack_arg_nodes: ?std.StringHashMap([]const *const Node),
        pack_param_count: ?std.StringHashMap(u32),
        pack_arg_types: ?std.StringHashMap([]const TypeId),
        inline_return_target: ?InlineExit,
        inline_arg_frame: ?*const lower_comptime.InlineArgFrame,
        error_boundary: ?ErrorBoundary,
        narrowed: std.AutoHashMap(BindingId, []const []const CallArgument),
        open_calls: std.ArrayList(OpenCall),
        argument_path: std.ArrayList(CallArgument),
        narrowed_refs: std.AutoHashMap(Ref, usize),
        literal_local_refs: std.AutoHashMap(Ref, LiteralLocal),
        break_target: ?BlockId,
        continue_target: ?BlockId,
        loop_defer_base: usize,
        build_scopes: std.ArrayList(lower_build_block.Scope),
        forming_instance: ?u32,
        inline_call: ?lower_returns.InlineCall,
        comptime_param_nodes: ?std.StringHashMap(lower_comptime.ComptimeArgument),
        diagnostics: ?*errors.DiagnosticList,

        pub fn enter(l: *Lowering) FnBodyReentry {
            const g = FnBodyReentry{
                .l = l,
                .diagnostics = l.diagnostics,
                .cursor = l.builder.cursor,
                .scope = l.scope,
                .defer_base = l.func_defer_base,
                .force_block_value = l.force_block_value,
                .context = l.lexicalContext(),
                .module_const_frame = l.module_const_frame,
                .struct_const_frame = l.struct_const_frame,
                .type_bindings = l.type_bindings,
                .comptime_value_bindings = l.comptime_value_bindings,
                .range_cursor = l.range_cursor,
                .target_type = l.target_type,
                .cast_operand = l.cast_operand,
                .static_literal = l.static_literal,
                .static_initializer = l.static_initializer,
                .global_initializer = l.global_initializer,
                .jni_env_base = l.jni_env_stack_base,
                .pack_arg_nodes = l.pack_arg_nodes,
                .pack_param_count = l.pack_param_count,
                .pack_arg_types = l.pack_arg_types,
                .inline_return_target = l.inline_return_target,
                .inline_arg_frame = l.inline_arg_frame,
                .error_boundary = l.error_boundary,
                // Flow narrowing is lexical to one function body — a nested
                // (closure / local-fn) lowering starts with a fresh, empty
                // narrowing state and the outer state is restored after.
                .narrowed = l.narrowed,
                .open_calls = l.open_calls,
                .argument_path = l.argument_path,
                .narrowed_refs = l.narrowed_refs,
                .literal_local_refs = l.literal_local_refs,
                // Loop targets and build replays are lexical to one body for
                // the same reasons `NestedBodyGuard` states.
                .break_target = l.break_target,
                .continue_target = l.continue_target,
                .loop_defer_base = l.loop_defer_base,
                .build_scopes = l.build_scopes,
                .forming_instance = l.forming_instance,
                .inline_call = l.inline_call,
                .comptime_param_nodes = l.comptime_param_nodes,
            };
            l.narrowed = std.AutoHashMap(BindingId, []const []const CallArgument).init(l.alloc);
            l.open_calls = .empty;
            l.argument_path = .empty;
            l.narrowed_refs = std.AutoHashMap(Ref, usize).init(l.alloc);
            l.literal_local_refs = std.AutoHashMap(Ref, LiteralLocal).init(l.alloc);
            l.break_target = null;
            l.continue_target = null;
            l.loop_defer_base = 0;
            l.build_scopes = .empty;
            l.forming_instance = null;
            // The `context.jni` Ref stack is lexical to ONE function's instruction
            // stream; move the visible base to the current top. Pack-fn mono
            // state is likewise lexical to the pack-fn body — null it so a
            // callee sharing a param NAME with the active pack doesn't fold the
            // outer mono's arity into its own `<name>.len`.
            l.jni_env_stack_base = l.jni_env_stack.items.len;
            l.pack_arg_nodes = null;
            l.pack_param_count = null;
            l.pack_arg_types = null;
            l.inline_return_target = null;
            l.inline_arg_frame = null;
            l.error_boundary = null;
            l.func_defer_base = l.defer_stack.items.len;
            l.force_block_value = false;
            l.module_const_frame = null;
            l.struct_const_frame = null;
            l.range_cursor = null;
            l.target_type = null;
            l.cast_operand = null;
            l.static_literal = false;
            l.static_initializer = false;
            l.global_initializer = null;
            return g;
        }

        /// A body lowered once and kept for every later caller reports its
        /// errors under a caller's muted pass too.
        pub fn enterKept(l: *Lowering) FnBodyReentry {
            const g = enter(l);
            l.diagnostics = l.diagnostics orelse l.muted_diagnostics;
            return g;
        }

        /// A declared body is lowered once and shared by every caller, so no
        /// caller's generic substitution or comptime parameter reaches it.
        pub fn enterCached(l: *Lowering) FnBodyReentry {
            const g = enterKept(l);
            l.type_bindings = null;
            l.comptime_value_bindings = null;
            l.comptime_param_nodes = null;
            l.inline_call = null;
            return g;
        }

        pub fn restore(g: FnBodyReentry) void {
            const l = g.l;
            l.diagnostics = g.diagnostics;
            l.restoreLexicalContext(g.context);
            l.module_const_frame = g.module_const_frame;
            l.struct_const_frame = g.struct_const_frame;
            l.type_bindings = g.type_bindings;
            l.comptime_value_bindings = g.comptime_value_bindings;
            l.range_cursor = g.range_cursor;
            l.target_type = g.target_type;
            l.cast_operand = g.cast_operand;
            l.static_literal = g.static_literal;
            l.static_initializer = g.static_initializer;
            l.global_initializer = g.global_initializer;
            l.scope = g.scope;
            l.func_defer_base = g.defer_base;
            l.force_block_value = g.force_block_value;
            l.builder.restoreCursor(g.cursor);
            l.jni_env_stack_base = g.jni_env_base;
            l.pack_arg_nodes = g.pack_arg_nodes;
            l.pack_param_count = g.pack_param_count;
            l.pack_arg_types = g.pack_arg_types;
            l.inline_return_target = g.inline_return_target;
            l.inline_arg_frame = g.inline_arg_frame;
            l.error_boundary = g.error_boundary;
            l.narrowed.deinit();
            l.narrowed = g.narrowed;
            l.open_calls.deinit(l.alloc);
            l.open_calls = g.open_calls;
            l.argument_path.deinit(l.alloc);
            l.argument_path = g.argument_path;
            l.narrowed_refs.deinit();
            l.narrowed_refs = g.narrowed_refs;
            l.literal_local_refs.deinit();
            l.literal_local_refs = g.literal_local_refs;
            l.break_target = g.break_target;
            l.continue_target = g.continue_target;
            l.loop_defer_base = g.loop_defer_base;
            l.build_scopes.deinit(l.alloc);
            l.build_scopes = g.build_scopes;
            l.forming_instance = g.forming_instance;
            l.inline_call = g.inline_call;
            l.comptime_param_nodes = g.comptime_param_nodes;
        }
    };

    /// Save + clear + restore the state that is lexical to ONE function body,
    /// around a nested body lowering that does NOT go through `FnBodyReentry` —
    /// closure literals, generic/pack/comptime monomorphization, synthesized
    /// stubs. Each lowers a SEPARATE function, so none of the enclosing body's
    /// per-body state may be visible inside it:
    ///
    /// - flow narrowing: the nested body's `Ref` space (reset by
    ///   `beginFunction`) OVERLAPS the outer function's, so the outer
    ///   `narrowed_refs` indices would falsely match and permit an UNSOUND
    ///   unwrap of a non-present optional;
    /// - loop targets: `break_target` / `continue_target` name BASIC BLOCKS of
    ///   the enclosing function, so a `break` in the nested body would branch
    ///   across a function boundary;
    /// - build replays: a `@BuildBlock` scope intercepts expression statements
    ///   of ITS OWN block only (spec §7.2), never of a function lowered while
    ///   that replay happens to be on the stack;
    /// - the inlined-body exit: `inline_return_target` names a slot in the
    ///   ENCLOSING function's `Ref` space and a block of its CFG, so a `return`
    ///   in the nested body would store and branch across a function boundary;
    ///   `inline_arg_frame` names a scope of the enclosing function the same way.
    pub const NestedBodyGuard = struct {
        l: *Lowering,
        narrowed: std.AutoHashMap(BindingId, []const []const CallArgument),
        open_calls: std.ArrayList(OpenCall),
        argument_path: std.ArrayList(CallArgument),
        narrowed_refs: std.AutoHashMap(Ref, usize),
        literal_local_refs: std.AutoHashMap(Ref, LiteralLocal),
        break_target: ?BlockId,
        continue_target: ?BlockId,
        loop_defer_base: usize,
        build_scopes: std.ArrayList(lower_build_block.Scope),
        inline_return_target: ?InlineExit,
        inline_arg_frame: ?*const lower_comptime.InlineArgFrame,
        error_boundary: ?ErrorBoundary,
        current_fn_decl: ?*const ast.FnDecl,
        return_binder_decl: ?*const ast.FnDecl,
        return_binder_names: []const []const u8,
        pending_callable_return: ?*const ast.Node,
        fixed_callable_ret: ?TypeId,
        lambda_sig_target: ?lower_closure.CallableSig,
        module_const_frame: ?*const ConstFoldFrame,
        struct_const_frame: ?*const ConstValueFrame,
        type_bindings: ?std.StringHashMap(TypeId),
        comptime_value_bindings: ?std.StringHashMap(BoundInteger),
        range_cursor: ?*const RangeCursor,
        cast_operand: ?CastOperand,
        static_literal: bool,
        static_initializer: bool,
        forming_instance: ?u32,
        inline_call: ?lower_returns.InlineCall,
        comptime_param_nodes: ?std.StringHashMap(lower_comptime.ComptimeArgument),
        diagnostics: ?*errors.DiagnosticList,

        pub fn enter(l: *Lowering) NestedBodyGuard {
            const g = NestedBodyGuard{
                .l = l,
                .diagnostics = l.diagnostics,
                .pending_callable_return = l.pending_callable_return,
                .fixed_callable_ret = l.fixed_callable_ret,
                .lambda_sig_target = l.lambda_sig_target,
                .module_const_frame = l.module_const_frame,
                .struct_const_frame = l.struct_const_frame,
                .type_bindings = l.type_bindings,
                .comptime_value_bindings = l.comptime_value_bindings,
                .range_cursor = l.range_cursor,
                .narrowed = l.narrowed,
                .open_calls = l.open_calls,
                .argument_path = l.argument_path,
                .narrowed_refs = l.narrowed_refs,
                .literal_local_refs = l.literal_local_refs,
                .break_target = l.break_target,
                .continue_target = l.continue_target,
                .loop_defer_base = l.loop_defer_base,
                .build_scopes = l.build_scopes,
                .inline_return_target = l.inline_return_target,
                .inline_arg_frame = l.inline_arg_frame,
                .error_boundary = l.error_boundary,
                .current_fn_decl = l.current_fn_decl,
                .return_binder_decl = l.return_binder_decl,
                .return_binder_names = l.return_binder_names,
                .cast_operand = l.cast_operand,
                .static_literal = l.static_literal,
                .static_initializer = l.static_initializer,
                .forming_instance = l.forming_instance,
                .inline_call = l.inline_call,
                .comptime_param_nodes = l.comptime_param_nodes,
            };
            l.narrowed = std.AutoHashMap(BindingId, []const []const CallArgument).init(l.alloc);
            l.open_calls = .empty;
            l.argument_path = .empty;
            l.narrowed_refs = std.AutoHashMap(Ref, usize).init(l.alloc);
            l.literal_local_refs = std.AutoHashMap(Ref, LiteralLocal).init(l.alloc);
            l.break_target = null;
            l.continue_target = null;
            l.loop_defer_base = 0;
            l.build_scopes = .empty;
            l.inline_return_target = null;
            l.inline_arg_frame = null;
            l.error_boundary = null;
            l.current_fn_decl = null;
            l.return_binder_decl = null;
            l.return_binder_names = &.{};
            l.pending_callable_return = null;
            l.fixed_callable_ret = null;
            l.lambda_sig_target = null;
            l.cast_operand = null;
            l.static_literal = false;
            l.static_initializer = false;
            return g;
        }

        /// A body lowered once and kept for every later lowering reports its
        /// errors under a caller's muted pass too.
        pub fn enterKept(l: *Lowering) NestedBodyGuard {
            const g = enter(l);
            l.diagnostics = l.diagnostics orelse l.muted_diagnostics;
            return g;
        }

        pub fn enterCached(l: *Lowering) NestedBodyGuard {
            const g = enterKept(l);
            l.module_const_frame = null;
            l.struct_const_frame = null;
            l.type_bindings = null;
            l.comptime_value_bindings = null;
            l.comptime_param_nodes = null;
            l.inline_call = null;
            l.range_cursor = null;
            return g;
        }

        pub fn restore(g: NestedBodyGuard) void {
            g.l.diagnostics = g.diagnostics;
            g.l.narrowed.deinit();
            g.l.narrowed = g.narrowed;
            g.l.open_calls.deinit(g.l.alloc);
            g.l.open_calls = g.open_calls;
            g.l.argument_path.deinit(g.l.alloc);
            g.l.argument_path = g.argument_path;
            g.l.narrowed_refs.deinit();
            g.l.narrowed_refs = g.narrowed_refs;
            g.l.literal_local_refs.deinit();
            g.l.literal_local_refs = g.literal_local_refs;
            g.l.break_target = g.break_target;
            g.l.continue_target = g.continue_target;
            g.l.loop_defer_base = g.loop_defer_base;
            g.l.build_scopes.deinit(g.l.alloc);
            g.l.build_scopes = g.build_scopes;
            g.l.inline_return_target = g.inline_return_target;
            g.l.inline_arg_frame = g.inline_arg_frame;
            g.l.error_boundary = g.error_boundary;
            g.l.current_fn_decl = g.current_fn_decl;
            g.l.return_binder_decl = g.return_binder_decl;
            g.l.return_binder_names = g.return_binder_names;
            g.l.pending_callable_return = g.pending_callable_return;
            g.l.fixed_callable_ret = g.fixed_callable_ret;
            g.l.lambda_sig_target = g.lambda_sig_target;
            g.l.module_const_frame = g.module_const_frame;
            g.l.struct_const_frame = g.struct_const_frame;
            g.l.type_bindings = g.type_bindings;
            g.l.comptime_value_bindings = g.comptime_value_bindings;
            g.l.range_cursor = g.range_cursor;
            g.l.cast_operand = g.cast_operand;
            g.l.static_literal = g.static_literal;
            g.l.static_initializer = g.static_initializer;
            g.l.forming_instance = g.forming_instance;
            g.l.inline_call = g.inline_call;
            g.l.comptime_param_nodes = g.comptime_param_nodes;
        }
    };

    pub const UnfoldableProbe = struct { reached: bool = false };

    /// What a fold has reported, to return to.
    pub const ReportMark = struct { diagnostics: ?usize = null, assignability_errors: usize = 0 };

    pub fn reportMark(self: *const Lowering) ReportMark {
        return .{
            .diagnostics = if (self.diagnostics) |d| d.items.items.len else null,
            .assignability_errors = self.assignability_error_count,
        };
    }

    /// Drop what was reported since `mark`.
    pub fn dropReportsSince(self: *Lowering, mark: ReportMark) void {
        const d = self.diagnostics orelse return;
        d.items.shrinkRetainingCapacity(mark.diagnostics orelse return);
        self.assignability_error_count = mark.assignability_errors;
    }

    /// A `*ty` slot an initializer writes into.
    pub const TargetSlot = struct { ptr: Ref, ty: TypeId };

    /// Storage a struct literal allocated and built `value` in, in `func`.
    pub const LiteralStorage = struct { func: ?FuncId, value: Ref, ptr: Ref };

    /// Diagnostics off until `restore`, the list they would reach kept as
    /// `muted_diagnostics`.
    pub const Mute = struct {
        l: *Lowering,
        diagnostics: ?*errors.DiagnosticList,
        muted_diagnostics: ?*errors.DiagnosticList,

        pub fn enter(l: *Lowering) Mute {
            const m = Mute{ .l = l, .diagnostics = l.diagnostics, .muted_diagnostics = l.muted_diagnostics };
            if (l.diagnostics) |d| l.muted_diagnostics = d;
            l.diagnostics = null;
            return m;
        }

        pub fn restore(m: Mute) void {
            m.l.diagnostics = m.diagnostics;
            m.l.muted_diagnostics = m.muted_diagnostics;
        }
    };

    pub const SubstitutionPin = struct {
        l: *Lowering,
        type_bindings: ?std.StringHashMap(TypeId),
        comptime_value_bindings: ?std.StringHashMap(BoundInteger),
        type_view: TypeView,
        scope: ?*Scope,

        pub fn enter(l: *Lowering, substitution: DeclSubstitution) SubstitutionPin {
            const pin = SubstitutionPin{ .l = l, .type_bindings = l.type_bindings, .comptime_value_bindings = l.comptime_value_bindings, .type_view = l.type_view, .scope = l.scope };
            if (substitution.locals == .hidden) l.scope = null;
            switch (substitution.bindings) {
                .ambient => {},
                .own => |bindings| {
                    l.type_bindings = bindings;
                    l.comptime_value_bindings = null;
                },
                .instance => |instance| {
                    l.type_bindings = instance.types;
                    l.comptime_value_bindings = instance.values;
                },
            }
            l.enterTypeView(substitution.local_types);
            return pin;
        }

        pub fn restore(pin: SubstitutionPin) void {
            pin.l.type_bindings = pin.type_bindings;
            pin.l.comptime_value_bindings = pin.comptime_value_bindings;
            pin.l.type_view = pin.type_view;
            pin.l.scope = pin.scope;
        }
    };

    /// What a declared parameter or return asks of the value written at it. A
    /// callable binder asks for a SIGNATURE and never for a TypeId: the value
    /// keeps its own shape, and the bound only says what it must be callable at.
    pub const ParamDemand = union(enum) {
        none,
        coerce: TypeId,
        /// The type comes from the value, so anonymous fields have no contextual coercion.
        inferred: TypeId,
        callable: lower_closure.CallableSig,

        /// The type the demand coerces to. A callable binder has none.
        pub fn coerceType(d: ParamDemand) ?TypeId {
            return switch (d) {
                .coerce, .inferred => |t| t,
                .none, .callable => null,
            };
        }
    };

    /// The two typing channels a demand installs, restored together.
    pub const DemandScope = struct {
        l: *Lowering,
        target_type: ?TypeId,
        lambda_sig_target: ?lower_closure.CallableSig,

        pub fn restore(s: DemandScope) void {
            s.l.target_type = s.target_type;
            s.l.lambda_sig_target = s.lambda_sig_target;
        }
    };

    /// Install `d` on both typing channels for the value about to be lowered.
    /// `null` is the slot no parameter declares — a C-variadic tail — where the
    /// ambient target stands and no signature rides with it.
    pub fn enterDemand(self: *Lowering, d: ?ParamDemand) DemandScope {
        const scope = DemandScope{
            .l = self,
            .target_type = self.target_type,
            .lambda_sig_target = self.lambda_sig_target,
        };
        self.lambda_sig_target = null;
        switch (d orelse return scope) {
            .callable => |sig| {
                self.lambda_sig_target = sig;
                self.target_type = null;
            },
            .coerce => |t| self.target_type = if (t == .unresolved or t == .void) null else t,
            .inferred => |t| self.target_type = if (t == .unresolved or t == .void or self.module.types.isAnonStruct(t)) null else t,
            .none => self.target_type = null,
        }
        return scope;
    }

    pub const LoweredOperation = struct { node: *const Node, ty: TypeId };

    /// The target and the cast reach an operand is lowered under, restored
    /// together.
    pub const TargetScope = struct {
        l: *Lowering,
        target_type: ?TypeId,
        cast_reached: ?*const Node,

        pub fn restore(s: TargetScope) void {
            s.l.target_type = s.target_type;
            s.l.cast_reached = s.cast_reached;
        }
    };

    pub fn saveTarget(self: *Lowering) TargetScope {
        return .{ .l = self, .target_type = self.target_type, .cast_reached = self.cast_reached };
    }

    /// Reach `operand`, which `node` computes its value from at `node`'s own
    /// target. A cast's destination that reached `node` reaches `operand`,
    /// except as the type of an untyped numeric value: that value takes its
    /// default type, which the cast converts.
    pub fn reachOperand(self: *Lowering, node: *const Node, operand: *const Node) void {
        if (self.cast_reached != node) return;
        const untyped = program_index_mod.untypedConst(operand, self);
        if (untyped != null and untyped.? != .string) self.target_type = null else self.cast_reached = operand;
    }

    /// Lower `operand`, which `node` computes its value from at `node`'s own
    /// target (see `reachOperand`).
    pub fn lowerReachedOperand(self: *Lowering, node: *const Node, operand: *const Node) Ref {
        const saved = self.saveTarget();
        defer saved.restore();
        self.reachOperand(node, operand);
        return self.lowerExpr(operand);
    }

    pub fn init(module: *Module) Lowering {
        return .{
            .module = module,
            .builder = Builder.init(module),
            .alloc = module.alloc,
            .lowered_functions = std.StringHashMap(void).init(module.alloc),
            .authored_call_defaults = std.AutoHashMap(*const Node, AuthoredDefault).init(module.alloc),
            .mono_sites = std.ArrayList(DefaultCallSite).empty,
            .fn_decl_fids = std.AutoHashMap(imports_mod.DeclId, FuncId).init(module.alloc),
            .runtime_binding_fids = std.StringHashMap(FuncId).init(module.alloc),
            .global_decl_infos = std.AutoHashMap(*const ast.VarDecl, GlobalInfo).init(module.alloc),
            .lowered_fids = std.AutoHashMap(FuncId, void).init(module.alloc),
            .speculative_signatures = std.AutoHashMap(FuncId, *const ast.FnDecl).init(module.alloc),
            .nominal_name_authors = std.AutoHashMap(types.StringId, NominalAuthor).init(module.alloc),
            .templates = std.AutoHashMap(TypeId, lower_template.Template).init(module.alloc),
            .template_types = std.AutoHashMap(*const ast.FnDecl, TypeId).init(module.alloc),
            .template_aliases = std.StringHashMap(TypeId).init(module.alloc),
            .struct_instances = instances.Cache(TypeId).init(module.alloc),
            .type_function_instances = instances.Cache(TypeId).init(module.alloc),
            .type_function_mints = std.AutoHashMap(TypeId, instances.Key).init(module.alloc),
            .function_instances = instances.Cache(FuncId).init(module.alloc),
            .pack_instances = instances.Cache(FuncId).init(module.alloc),
            .inferred_returns = instances.Cache(lower_returns.Inferred).init(module.alloc),
            .protocol_instances = instances.Cache(TypeId).init(module.alloc),
            .protocol_instance_names = instances.Cache([]const u8).init(module.alloc),
            .instance_names = std.StringHashMap(void).init(module.alloc),
            .decl_identity_first = std.StringHashMap(*const anyopaque).init(module.alloc),
            .decl_identity_ids = std.AutoHashMap(*const anyopaque, u32).init(module.alloc),
            .plain_struct_authors = std.AutoHashMap(TypeId, PlainStructAuthor).init(module.alloc),
            .pending_struct_layouts = std.AutoHashMap(TypeId, PendingStructLayout).init(module.alloc),
            .protocol_impl_methods = std.AutoHashMap(ProtocolImplMethodKey, ProtocolImplMethod).init(module.alloc),
            .protocol_impl_decls = std.AutoHashMap(ProtocolConcreteKey, void).init(module.alloc),
            .protocol_impl_sites = std.AutoHashMap(ProtocolConcreteKey, std.ArrayList(lower_protocol.ImplSite)).init(module.alloc),
            .protocol_impl_receiver_types = std.AutoHashMap(*const ast.FnDecl, TypeId).init(module.alloc),
            .protocol_default_dispatch = null,
            .registered_protocol_impls = std.AutoHashMap(*const ast.ImplBlock, void).init(module.alloc),
            .registered_protocol_decls = std.AutoHashMap(*const ast.ProtocolDecl, void).init(module.alloc),
            .protocol_info_by_type = std.AutoHashMap(TypeId, program_index_mod.ProtocolDeclInfo).init(module.alloc),
            .protocol_ast_by_type = std.AutoHashMap(TypeId, *const ast.ProtocolDecl).init(module.alloc),
            .scanned_decls = std.AutoHashMap(*const ast.Node, void).init(module.alloc),
            .held_decls = std.AutoHashMap(imports_mod.DeclId, []const u8).init(module.alloc),
            .scanned_namespaces = .init(module.alloc),
            .active_scan_sources = std.StringHashMap(u32).init(module.alloc),
            .settled_namespaces = .init(module.alloc),
            .settled_decls = std.AutoHashMap(*const ast.Node, void).init(module.alloc),
            .layout_reserved_namespaces = .init(module.alloc),
            .layout_reserved_decls = std.AutoHashMap(*const ast.Node, void).init(module.alloc),
            .error_set_reserved_namespaces = .init(module.alloc),
            .error_set_reserved_decls = std.AutoHashMap(*const ast.Node, void).init(module.alloc),
            .clean_cursor_signatures = std.AutoHashMap(TypeId, void).init(module.alloc),
            .runtime_class_namespaces = std.AutoHashMap(*const ast.NamespaceDecl, void).init(module.alloc),
            .runtime_class_type_by_name = std.StringHashMap(TypeId).init(module.alloc),
            .local_type_names = std.StringHashMap(std.StringHashMap(void)).init(module.alloc),
            .body_local_fns = std.AutoHashMap(*const ast.FnDecl, void).init(module.alloc),
            .local_fn_bindings = std.StringHashMap(DeclSubstitution.Instance).init(module.alloc),
            .local_fn_names = .init(module.alloc),
            .body_local_structs = std.AutoHashMap(*const ast.StructDecl, DeclSubstitution.Instance).init(module.alloc),
            .local_type_owners = std.AutoHashMap(*const Node, LambdaOwner).init(module.alloc),
            .local_type_copies = std.AutoHashMap(LocalTypeSite, *const Node).init(module.alloc),
            .writer_types = std.AutoHashMap(*const anyopaque, ?*const LocalTypes).init(module.alloc),
            .anon_default_views = std.AutoHashMap(TypeId, ?*const LocalTypes).init(module.alloc),
            .body_written = std.AutoHashMap(TypeId, void).init(module.alloc),
            .struct_defaults_by_tid = std.AutoHashMap(TypeId, []const ?*const Node).init(module.alloc),
            .variant_defaults_by_tid = std.AutoHashMap(TypeId, []const ?*const Node).init(module.alloc),
            .enum_instance_bindings = std.AutoHashMap(TypeId, DeclSubstitution.Instance).init(module.alloc),
            .struct_const_by_tid = std.AutoHashMap(StructConstTidKey, StructConstInfo).init(module.alloc),
            .unique_lambdas = std.AutoHashMap(TypeId, lower_closure.UniqueLambda).init(module.alloc),
            .lifted_callables = std.AutoHashMap(TypeId, TypeId).init(module.alloc),
            .callable_nominals = std.AutoHashMap(TypeId, lower_protocol.CallableNominal).init(module.alloc),
            .persist_trampolines = std.AutoHashMap(TypeId, inst_mod.FuncId).init(module.alloc),
            .fn_pointer_thunks = std.AutoHashMap(TypeId, inst_mod.FuncId).init(module.alloc),
            .open_sets = std.AutoHashMap(*const ast.OpenSetDecl, lower_open_set.Set).init(module.alloc),
            .open_set_by_type = std.AutoHashMap(TypeId, *const ast.OpenSetDecl).init(module.alloc),
            .open_variant_of = std.AutoHashMap(TypeId, *const ast.OpenSetDecl).init(module.alloc),
            .open_set_dependents = std.AutoHashMap(TypeId, std.ArrayList(lower_open_set.Dependent)).init(module.alloc),
            .open_set_relayout = std.AutoHashMap(TypeId, void).init(module.alloc),
            .open_set_generic_members = std.AutoHashMap(*const ast.OpenSetDecl, void).init(module.alloc),
            .open_set_generic_pending = std.ArrayList(lower_open_set.PendingGenericMember).empty,
            .open_set_tags = std.AutoHashMap(mod_mod.Module.OpenSetMember, i64).init(module.alloc),
            .open_set_tables = std.AutoHashMap(TypeId, inst_mod.GlobalId).init(module.alloc),
            .static_arrays = lower_comptime.StaticArrays.init(module.alloc),
            .open_set_dispatch = std.AutoHashMap(lower_open_set.MethodKey, usize).init(module.alloc),
            .open_set_arms = std.AutoHashMap(lower_open_set.ArmKey, inst_mod.FuncId).init(module.alloc),
            .struct_instance_bindings = std.StringHashMap(InstanceBindings).init(module.alloc),
            .struct_instance_template = std.StringHashMap([]const u8).init(module.alloc),
            .struct_instance_author = std.StringHashMap(*const ast.StructDecl).init(module.alloc),
            .protocol_thunk_map = std.AutoHashMap(ProtocolConcreteKey, *lower_protocol.ConcreteVtable).init(module.alloc),
            .protocol_dispatch = std.AutoHashMap(ProtocolKey, *lower_protocol.ProtocolDispatch).init(module.alloc),
            .protocol_vtable_type_map = std.StringHashMap(TypeId).init(module.alloc),
            .protocol_vtable_type_by_type = std.AutoHashMap(TypeId, TypeId).init(module.alloc),
            .protocol_vtable_global_map = std.AutoHashMap(ProtocolConcreteKey, inst_mod.GlobalId).init(module.alloc),
            .expansion = lower_worklist.Worklist.init(module.alloc),
            .param_impl_map = std.StringHashMap(std.ArrayList(ParamImplEntry)).init(module.alloc),
            .param_protocol_instances = std.AutoHashMap(TypeId, ParamProtocolInstance).init(module.alloc),
            .param_impl_pack_map = std.StringHashMap(std.ArrayList(PackParamImplEntry)).init(module.alloc),
            .param_impl_generic_map = std.StringHashMap(std.ArrayList(GenericParamImplEntry)).init(module.alloc),
            .reported_impl_overlaps = std.StringHashMap(void).init(module.alloc),
            .struct_const_map = std.StringHashMap(StructConstInfo).init(module.alloc),
            .extern_name_map = std.StringHashMap([]const u8).init(module.alloc),
            .comptime_constants = std.StringHashMap(ComptimeValue).init(module.alloc),
            .comptime_type_lists = std.StringHashMap([]const TypeId).init(module.alloc),
            .comptime_type_list_aliases = std.StringHashMap([]const u8).init(module.alloc),
            .narrowed = std.AutoHashMap(BindingId, []const []const CallArgument).init(module.alloc),
            .diag_enclosing_seen = std.StringHashMap(void).init(module.alloc),
            .lambda_env_types = std.AutoHashMap(LambdaKey, TypeId).init(module.alloc),
            .init_recipe_owners = std.AutoHashMap(FuncId, LambdaOwner).init(module.alloc),
            .instance_owners = instances.Cache(u32).init(module.alloc),
            .env_lambdas = std.AutoHashMap(TypeId, EnvLambda).init(module.alloc),
            .env_lambda_sigs = std.AutoHashMap(TypeId, lower_closure.CallableSig).init(module.alloc),
            .materializing_lambdas = std.AutoHashMap(TypeId, void).init(module.alloc),
            .alias_cycle_diagnosed = std.AutoHashMap(usize, void).init(module.alloc),
            .resolving_type_aliases = std.AutoHashMap(imports_mod.DeclId, void).init(module.alloc),
            .comptime_global_names = std.StringHashMap(void).init(module.alloc),
            .lowering_comptime_globals = std.AutoHashMap(imports_mod.DeclId, void).init(module.alloc),
            .narrowed_refs = std.AutoHashMap(Ref, usize).init(module.alloc),
            .literal_local_refs = std.AutoHashMap(Ref, LiteralLocal).init(module.alloc),
            .convert_reentrancy = std.AutoHashMap(u64, void).init(module.alloc),
            .inferred_error_sets = std.AutoHashMap(imports_mod.DeclId, []const u32).init(module.alloc),
            .impl_method_names = std.StringHashMap(void).init(module.alloc),
            .shape_inferred_sets = std.StringHashMap([]const u32).init(module.alloc),
            .inferred_channels = std.AutoHashMap(imports_mod.DeclId, TypeId).init(module.alloc),
            .program_index = ProgramIndex.init(module.alloc),
        };
    }

    /// A freshly allocated AST node for compiler-synthesized source (a dispatch
    /// call, an `@Init` recipe body). Lives on the lowering arena, so it
    /// outlives every deferred lowering that may still read it.
    pub fn synthNode(self: *Lowering, data: ast.Node.Data, span: ast.Span, src: ?[]const u8) *Node {
        const n = self.alloc.create(Node) catch @panic("out of memory");
        n.* = .{ .data = data, .span = span, .source_file = src };
        return n;
    }

    // ── Layout delegators ───────────────────────────────────────────

    /// Byte size of an IR type matching LLVM's type layout.
    pub fn typeSizeBytes(self: *Lowering, ty: TypeId) usize {
        return self.module.types.typeSizeBytes(ty);
    }

    pub fn typeAlignBytes(self: *Lowering, ty: TypeId) usize {
        return self.module.types.typeAlignBytes(ty);
    }

    fn resolveReturnType2(self: *Lowering, rt: ?*const Node) TypeId {
        if (rt) |r| return type_bridge.resolveAstType(r, &self.module.types, &self.program_index);
        return .void;
    }

    // ── Type-resolution delegators ──────────────────────────────────

    pub fn resolveReturnType(self: *Lowering, fd: *const ast.FnDecl) TypeId {
        if (lower_returns.answersReturn(self, fd)) return lower_returns.typeOfDeclaration(self, fd);
        // A bare-paren multi-return signature `(A, B)` is valid HERE (return
        // position); it resolves to its reused tuple TypeId. Misuse as a VALUE
        // type (a param / field / var annotation) is rejected at those sites
        // (`resolveParamType` et al.), not in the common resolver — return
        // types are re-resolved in many places (call-result typing, protocol
        // impls) that a central reject would wrongly trip.
        return self.withInferredChannel(fd, self.resolveTypeWithBindings(fd.return_type.?));
    }

    pub const refuseUntypedReturn = lower_returns.refuseUntyped;
    pub const returnOfCallee = lower_returns.returnOfCallee;
    pub const writtenReturn = lower_returns.writtenReturn;
    pub const returnOfSlot = lower_returns.returnOfSlot;
    pub const bindingType = lower_returns.bindingType;

    /// A bare-paren `(A, B)` multi-return SIGNATURE is valid only as a
    /// function/closure return type — never as a VALUE type (a parameter /
    /// variable / field annotation). A positional product is `.{ … }`; a named
    /// product is `struct { x: A; y: B }`. Emits a diagnostic and returns true
    /// when `node` is a `ReturnTypeExpr`. (`what` names the offending
    /// position, e.g. "parameter" / "variable" / "field".)
    pub fn rejectMultiReturnValueType(self: *Lowering, node: *const ast.Node, what: []const u8) bool {
        if (node.data != .return_type_expr) return false;
        if (self.diagnostics) |d| {
            d.addFmt(.err, node.span, "a bare-paren `(A, B)` is a multi-return signature, valid only as a return type; a {s} uses a named struct or a positional `.{{ … }}`", .{what});
        }
        return true;
    }

    pub fn resolveParamType(self: *Lowering, p: *const ast.Param) TypeId {
        // A plain value param with no annotation can only be typed from
        // context (a lambda's target closure signature). When `resolveParamType`
        // is reached for one, there is no such context — so it's a genuine
        // "missing annotation" error, not an 8-byte-int guess. (Comptime/
        // variadic pack params also carry `inferred_type` but get their types
        // from per-call substitution, so they're exempt here.)
        if (p.type_expr.data == .inferred_type and !p.is_comptime and !p.is_variadic and !p.is_pack) {
            if (self.diagnostics) |d| {
                d.addFmt(.err, p.type_expr.span, "parameter '{s}' has no type annotation", .{p.name});
            }
            return .unresolved;
        }
        // A bare-paren `(A, B)` is a MULTI-RETURN signature, valid only as a
        // return type — not a parameter value type.
        if (self.rejectMultiReturnValueType(p.type_expr, "parameter")) return .unresolved;
        const declared_ty = self.resolveTypeWithBindings(p.type_expr);
        // A `$I/@Init(T)` parameter whose binder is not yet bound resolves to
        // the FORMATION REQUEST for `T` (§5.2): argument lowering keys on it and
        // forms the implementor that binds `$I`. Once bound — inside the
        // monomorphized body, or at a forwarding call — the binder resolves to
        // that implementor above and this arm is not reached.
        if (declared_ty == .unresolved and !p.is_variadic) {
            if (lower_init_plan.formationRequest(self, p)) |request| return request;
            if (lower_build_block.formationRequest(self, p)) |request| return request;
        }
        if (p.is_variadic) {
            // Two surface forms:
            //   - `name: ..T` — declared_ty is the element type;
            //     wrap to receive a `[]T` slice.
            //   - `..name: []T` — declared_ty is already the slice
            //     type; use it as-is. Wrapping here would double up to
            //     `[][]T` and downstream LLVM emission crashes when the
            //     caller's argument-marshal pack produces a `[]T` that
            //     doesn't match the callee's stored param shape.
            if (self.module.types.sliceInfoOf(declared_ty) != null) return declared_ty;
            // `..xs: Name` is a slice only when `Name` resolves to one.
            const names_its_slice = !p.is_pack and switch (p.type_expr.data) {
                .type_expr, .parameterized_type_expr => true,
                else => false,
            };
            if (names_its_slice) {
                if (declared_ty != .unresolved) if (self.diagnostics) |d|
                    d.addFmt(.err, p.type_expr.span, "a variadic's type must be a slice", .{});
                return .unresolved;
            }
            return self.module.types.sliceOf(declared_ty);
        }
        return declared_ty;
    }

    pub fn resolveType(self: *Lowering, type_ann: *const Node) TypeId {
        return self.resolveTypeWithBindings(type_ann);
    }

    pub fn resolveTypeInEnvironment(self: *Lowering, environment: ?imports_mod.EnvironmentId, type_ann: *const Node) TypeId {
        const saved = self.lexicalContext();
        defer self.restoreLexicalContext(saved);
        if (environment) |env| self.setCurrentEnvironment(env);
        if (type_ann.lexical_block != null) self.setDeclarationContext(type_ann);
        return self.resolveType(type_ann);
    }

    pub fn resolveParamTypeInEnvironment(self: *Lowering, environment: ?imports_mod.EnvironmentId, p: *const ast.Param) TypeId {
        const saved = self.lexicalContext();
        defer self.restoreLexicalContext(saved);
        if (environment) |env| self.setCurrentEnvironment(env);
        if (p.type_expr.lexical_block != null) self.setDeclarationContext(p.type_expr);
        return self.resolveParamType(p);
    }

    /// Resolve one declared function parameter in its authoring domain while
    /// preserving the exact receiver type recorded for protocol impl/default
    /// methods. A synthesized default's body belongs to the protocol module,
    /// but its synthetic `self: *Target` belongs to one concrete nominal
    /// TypeId and must never be text-resolved in that foreign module.
    pub fn resolveDeclParamType(self: *Lowering, fd: *const ast.FnDecl, index: usize) TypeId {
        std.debug.assert(index < fd.params.len);
        if (index == 0) {
            if (self.protocol_impl_receiver_types.get(fd)) |receiver_ty| return receiver_ty;
        }
        return self.resolveParamTypeInEnvironment(self.functionEnvironment(fd), &fd.params[index]);
    }

    /// Construct a `TypeResolver` view over the current lowering state (borrows
    /// only; cheap by-value, reflects current `diagnostics` / `program_index`).
    pub fn typeResolver(self: *Lowering) TypeResolver {
        return .{
            .alloc = self.alloc,
            .types = &self.module.types,
            .diagnostics = self.diagnostics,
            .index = &self.program_index,
            .environment = self.current_environment,
        };
    }

    /// Snapshot the active resolution context for `TypeResolver`.
    fn resolveEnv(self: *Lowering) ResolveEnv {
        return .{
            .type_bindings = if (self.type_bindings) |*tb| tb else null,
            .target_type = self.target_type,
        };
    }

    /// Inner-type recursion hook for `TypeResolver.resolveCompound`: resolves a
    /// child type node through the full stateful resolver, so generic structs /
    /// bindings / aliases in element position keep their resolution.
    pub fn resolveInner(self: *Lowering, node: *const Node) TypeId {
        return self.resolveTypeWithBindings(node);
    }

    /// The type of a `name := value;` field, its default's: the one a local
    /// declared that way takes. Null while the default has none.
    pub fn defaultType(self: *Lowering, default: *const Node) ?TypeId {
        const saved_scope = self.scope;
        const saved_target = self.target_type;
        self.scope = null;
        self.target_type = null;
        defer {
            self.scope = saved_scope;
            self.target_type = saved_target;
        }
        const ty = switch (default.data) {
            .comptime_expr => |ce| self.runGlobalType(self.inferExprType(ce.expr)),
            else => self.inferExprType(default),
        };
        return if (lower_decl.typeCarriesUnresolved(&self.module.types, ty)) null else ty;
    }

    pub fn expandStructSpread(self: *Lowering, node: *const Node, start: usize) ?[]const types.TypeInfo.StructInfo.Field {
        const operand = node.data.spread_expr.operand;
        if (self.packResolver().packTypeElems(operand)) |tys| {
            const fields = self.alloc.alloc(types.TypeInfo.StructInfo.Field, tys.len) catch @panic("out of memory");
            for (tys, fields, start..) |ty, *field, i| {
                field.* = .{
                    .name = self.module.types.internString(std.fmt.allocPrint(self.alloc, "{d}", .{i}) catch @panic("out of memory")),
                    .ty = ty,
                };
            }
            return fields;
        }
        const ty = self.resolveTypeWithBindings(operand);
        if (self.pending_struct_layouts.get(ty)) |pending| {
            switch (pending.state) {
                .pending => {
                    const saved_types = self.type_bindings;
                    const saved_values = self.comptime_value_bindings;
                    const saved_packs = self.pack_bindings;
                    const saved_pack_types = self.pack_arg_types;
                    self.type_bindings = null;
                    self.comptime_value_bindings = null;
                    self.pack_bindings = null;
                    self.pack_arg_types = null;
                    defer {
                        self.type_bindings = saved_types;
                        self.comptime_value_bindings = saved_values;
                        self.pack_bindings = saved_packs;
                        self.pack_arg_types = saved_pack_types;
                    }
                    self.registerStructDecl(pending.author.decl, pending.author.source);
                },
                .resolving => {
                    if (self.diagnostics) |d| d.add(.err, "struct member spread has a circular layout dependency", node.span);
                    return null;
                },
            }
        }
        return type_bridge.structSpreadFields(&self.module.types, ty) catch |err| {
            if (self.diagnostics) |d| d.add(.err, switch (err) {
                error.InvalidOperand => "struct member spread requires a pack or struct type",
                error.PrivateField => "cannot spread a struct containing a private field",
            }, node.span);
            return null;
        };
    }

    /// Whether the code being resolved is written inside a function body: it
    /// has live scopes of its own, or its writer's view holds local types.
    pub fn writtenInBody(self: *const Lowering) bool {
        return self.type_view.captured != null or self.scope != self.type_view.floor;
    }

    pub fn recordStructDefaults(self: *Lowering, ty: TypeId, defaults: []const ?*const Node) void {
        for (defaults) |default| {
            if (default != null) break;
        } else return;
        for (defaults) |default| {
            if (default) |node| {
                if (node.source_file == null) @constCast(node).source_file = self.current_source_file;
            }
        }
        // One written anonymous struct is one TypeId, first resolved where it is written.
        if (self.module.types.isAnonStruct(ty)) {
            const view = self.anon_default_views.getOrPut(ty) catch @panic("out of memory");
            if (!view.found_existing) {
                view.value_ptr.* = self.captureLocalTypes();
                self.recordWrittenInBody(ty);
            }
        } else self.recordWrittenInBody(ty);
        self.struct_defaults_by_tid.put(ty, defaults) catch @panic("out of memory");
    }

    fn recordWrittenInBody(self: *Lowering, ty: TypeId) void {
        if (self.writtenInBody()) self.body_written.put(ty, {}) catch @panic("out of memory");
    }

    /// What the defaults of `ty`, a type no declaration table holds, see of
    /// the locals in scope where they lower.
    pub fn writtenLocals(self: *const Lowering, ty: TypeId) DeclSubstitution.Locals {
        return if (self.body_written.contains(ty)) .visible else .hidden;
    }

    pub fn recordVariantDefaults(self: *Lowering, ty: TypeId, defaults: []const ?*const Node) void {
        if (defaults.len == 0) return;
        for (defaults) |default| {
            if (default) |node| {
                if (node.source_file == null) @constCast(node).source_file = self.current_source_file;
            }
        }
        const recorded = self.variant_defaults_by_tid.getOrPut(ty) catch @panic("out of memory");
        if (!recorded.found_existing) self.recordWrittenInBody(ty);
        recorded.value_ptr.* = defaults;
    }

    /// Whether initializer `node` builds its value in the slot it
    /// initializes, as a struct literal, an array literal and `@default` do.
    pub fn initializesInPlace(node: *const Node) bool {
        return node.data == .struct_literal or node.data == .array_literal or node.data == .default_value;
    }

    /// `target_slot`, cleared so nothing its taker lowers reads it.
    pub fn takeTargetSlot(self: *Lowering) ?TargetSlot {
        defer self.target_slot = null;
        return self.target_slot;
    }

    /// Where `dest` holds a `ty`: the slot itself, or the payload of a `?ty`
    /// slot that flags presence beside its payload, at the slot's start.
    pub fn slotFor(self: *Lowering, dest: ?TargetSlot, ty: TypeId) ?Ref {
        const d = dest orelse return null;
        if (d.ty == ty) return d.ptr;
        if (d.ty.isBuiltin()) return null;
        const info = self.module.types.get(d.ty);
        if (info != .optional or info.optional.child != ty or self.module.types.optionalShape(ty) != .flag) return null;
        return self.builder.structGepTyped(d.ptr, 0, self.module.types.ptrTo(ty), d.ty);
    }

    /// The storage a struct literal built `value` in, when `value` is the
    /// last such literal's, in the function being lowered.
    pub fn takeLiteralStorage(self: *Lowering, value: Ref) ?Ref {
        const built = self.literal_storage orelse return null;
        self.literal_storage = null;
        if (built.func != self.builder.cursor.func or built.value != value) return null;
        return built.ptr;
    }

    /// TYPE-NAME twin of `resolveInner` for callers holding a name rather than
    /// an AST node (e.g. an error-set reference `!Named`) — routed through the
    /// visibility-aware `resolveNominalLeaf`, so a same-name-shadowed set
    /// resolves to the querying module's own author. A namespaced spelling
    /// (`ns.Set`) pins its leaf in the module the prefix selects; any other
    /// dotted spelling stays a bare leaf.
    pub fn resolveName(self: *Lowering, name: []const u8) TypeId {
        if (self.namespacedLeafType(name, false)) |leaf| return leaf;
        return self.resolveNominalLeaf(name, false, null);
    }

    pub fn aliasType(self: *Lowering, name: []const u8) ?TypeId {
        return self.program_index.lookup(.type_alias, name);
    }

    pub fn errorOwnerSource(self: *Lowering) StringId {
        return self.module.types.internString(self.current_source_file orelse "");
    }

    pub fn refuseInferredArrayLength(self: *Lowering, span: ast.Span) void {
        if (self.diagnostics) |d|
            d.add(.err, "inferred array length '[_]' needs an array literal or an initialized binding", span);
    }

    pub fn checkTypeNodeNoInferredArray(self: *Lowering, node: *const Node) void {
        switch (node.data) {
            .array_type_expr => |at| {
                if (at.length == null) {
                    self.refuseInferredArrayLength(node.span);
                    return;
                }
                self.checkTypeNodeNoInferredArray(at.element_type);
            },
            .pointer_type_expr => |pt| self.checkTypeNodeNoInferredArray(pt.pointee_type),
            .optional_type_expr => |ot| self.checkTypeNodeNoInferredArray(ot.inner_type),
            .many_pointer_type_expr => |mp| self.checkTypeNodeNoInferredArray(mp.element_type),
            .slice_type_expr => |st| self.checkTypeNodeNoInferredArray(st.element_type),
            .tuple_type_expr => |tt| for (tt.field_types) |ft| self.checkTypeNodeNoInferredArray(ft),
            .return_type_expr => |rt| for (rt.field_types) |ft| self.checkTypeNodeNoInferredArray(ft),
            .function_type_expr => |ft| {
                for (ft.param_types) |pt| self.checkTypeNodeNoInferredArray(pt);
                if (ft.return_type) |rt| self.checkTypeNodeNoInferredArray(rt);
            },
            .closure_type_expr => |ct| {
                for (ct.param_types) |pt| self.checkTypeNodeNoInferredArray(pt);
                if (ct.return_type) |rt| self.checkTypeNodeNoInferredArray(rt);
            },
            .parameterized_type_expr => |pt| for (pt.args) |a| self.checkTypeNodeNoInferredArray(a),
            else => {},
        }
    }

    /// Fixed-array dimension hook for `TypeResolver.resolveCompound`. A literal
    /// `[16]T` and a named-const `N :: 16; [N]T` must resolve to the SAME length:
    /// the dimension folds to a compile-time integer (looked up in the comptime /
    /// value / module-const tables the stateful lowering owns) and is narrowed to
    /// `u32` through the single range-checked `program_index.foldDimU32` — never a
    /// bare `@intCast`, so an oversized-but-valid `i64` dim (`[5_000_000_000]`)
    /// diagnoses instead of panicking the compiler. A dimension that
    /// isn't a compile-time integer (or doesn't fit a `u32`) is a hard error:
    /// emit a diagnostic so the driver aborts (`hasErrors()`), then return a
    /// harmless `0` so body lowering finishes without touching the `.unresolved`
    /// sentinel (which would `@panic` in `sizeOf` mid-lowering, before the
    /// diagnostic surfaces). The diagnostic — not the returned length — is what
    /// guarantees no garbage ships.
    pub fn resolveArrayLen(self: *Lowering, len_node: *const Node) ?u32 {
        const result = program_index_mod.foldDimU32(len_node, self, 0);
        if (result == .ok) return result.ok;
        if (result == .not_const and lower_decl.pendingReadWaits(self, len_node)) return null;
        // A non-const / oversized / negative dim is a hard error. Emit the
        // shared diagnostic (single wording source — `program_index.reportDimError`,
        // also used by the stateless alias path so the two cannot diverge) and
        // return null so `resolveCompound` yields the `.unresolved` sentinel — NO
        // fabricated length (a `0` here gives a 0-byte alloca and OOB
        // element access). Lowering the binding never computes the failed type's
        // size: `alloca` records the type but defers `sizeOf` to LLVM emission,
        // which the emitted diagnostic pre-empts via `hasErrors()`, and a
        // downstream use of the `.unresolved`-typed value is poison-suppressed (a
        // field access stays silent — `emitFieldError`). So the failure surfaces
        // as ONE clean diagnostic and never reaches the `sizeOf` panic.
        if (self.diagnostics) |d| program_index_mod.reportDimError(d, len_node.span, result);
        return null;
    }

    /// Resolve the `Len` argument of `@Slice(T, Len)`: the length word's type.
    /// Only an integer type carries a length, so anything else is a hard error
    /// and yields the `.unresolved` sentinel.
    pub fn resolveSliceLenType(self: *Lowering, len_node: *const Node) ?TypeId {
        const ty = self.resolveTypeWithBindings(len_node);
        if (ty == .unresolved) return null;
        if (self.module.types.isIntegerType(ty)) return ty;
        if (self.diagnostics) |d|
            d.addFmt(.err, len_node.span, "@Slice length type must be an integer type, got '{s}'", .{self.formatTypeName(ty)});
        return null;
    }

    /// Resolve the `N` argument of `@int(N, .signed)`: the bit width, folded
    /// through the shared const evaluator. An out-of-range or non-const width
    /// is a hard error and yields null; the caller poisons rather than
    /// fabricating a width.
    pub fn resolveIntWidth(self: *Lowering, width_node: *const Node) ?u8 {
        const out_of_range: i128 = switch (program_index_mod.foldDimU32(width_node, self, 1)) {
            .ok => |n| if (n <= types.max_int_width) return @intCast(n) else n,
            .below_min, .too_large => |v| v,
            .non_integral_float => |v| {
                if (self.diagnostics) |d|
                    d.addFmt(.err, width_node.span, "@int width must be an integer, but '{d}' is a non-integral float", .{v});
                return null;
            },
            .not_const => {
                if (self.diagnostics) |d|
                    d.addFmt(.err, width_node.span, "@int width must be a compile-time integer constant from 1 to 64", .{});
                return null;
            },
        };
        if (self.diagnostics) |d|
            d.addFmt(.err, width_node.span, "@int width {d} is out of range — an integer is 1 to 64 bits wide", .{out_of_range});
        return null;
    }

    /// Resolve the signedness argument of `@int(N, .signed)`. The choice is an
    /// enum literal, so no name in scope can shadow it.
    pub fn resolveIntSignedness(self: *Lowering, sign_node: *const Node) ?bool {
        if (sign_node.data == .enum_literal) {
            const choice = sign_node.data.enum_literal.name;
            if (std.mem.eql(u8, choice, "signed")) return true;
            if (std.mem.eql(u8, choice, "unsigned")) return false;
            if (self.diagnostics) |d|
                d.addFmt(.err, sign_node.span, "'.{s}' is not an @int signedness — write '.signed' or '.unsigned'", .{choice});
            return null;
        }
        if (self.diagnostics) |d|
            d.addFmt(.err, sign_node.span, "@int signedness is the choice '.signed' or '.unsigned'", .{});
        return null;
    }

    /// Leaf-name lookup for the shared dimension evaluator: a name bound to a
    /// compile-time integer across the three const tables.
    pub fn lookupDimName(self: *Lowering, name: []const u8) ?i128 {
        return self.comptimeIntNamed(name);
    }

    pub const LayoutQuery = struct {
        kind: enum { size, alignment },
        type_arg: *const Node,
    };

    pub fn layoutQuery(node: *const Node) ?LayoutQuery {
        const c = switch (node.data) {
            .call => |call| call,
            else => return null,
        };
        const name = switch (c.callee.data) {
            .identifier => |id| id.name,
            else => return null,
        };
        if (c.args.len != 1) return null;
        const kind: @FieldType(LayoutQuery, "kind") = if (std.mem.eql(u8, name, "@sizeOf"))
            .size
        else if (std.mem.eql(u8, name, "@alignOf"))
            .alignment
        else
            return null;
        return .{ .kind = kind, .type_arg = c.args[0] };
    }

    /// Where a folded number goes. A `fixed` position (an array dimension, a
    /// `::` constant, an `inline for` bound) keeps it where it is written; a
    /// `value` position is lowered when its fold declines.
    pub const FoldPosition = enum { fixed, value };

    pub fn evalConstCallInt(self: *Lowering, node: *const Node) ?i64 {
        return self.foldConstCallInt(node, .fixed);
    }

    pub fn foldConstCallInt(self: *Lowering, node: *const Node, position: FoldPosition) ?i64 {
        if (self.fieldCall(node) != null) return self.foldFieldInt(node, null);
        const query = layoutQuery(node) orelse return null;
        // A runtime Type arg is not a compile-time integer — and resolveTypeArg
        // would emit a spurious "unresolved type" diagnostic from this
        // SPECULATIVE fold context. Bail to the normal (dynamic) lowering.
        if (!self.isStaticTypeArg(query.type_arg)) return null;
        const ty = self.resolveTypeArg(query.type_arg);
        if (ty == .unresolved) return null;
        self.settleLayout(ty, node.span);
        // An open set's layout is not a number yet unless nothing can still grow
        // it: a fixed position keeps the number WHERE IT IS WRITTEN, so answering
        // it here would bake a size a member declared later contradicts. A value
        // position declines, and its lowering reads the frozen layout.
        if (self.openSetLayoutDependsOnSet(ty) and !self.openSetLayoutFinal(ty)) switch (position) {
            .value => return null,
            // Refused, not unfoldable: the measurement as it stands keeps the
            // type it dimensions well-formed for the rest of the pass, and the
            // build stops on the error before any of it is emitted.
            .fixed => self.refuseUnfrozenLayout(ty, node.span),
        };
        return switch (query.kind) {
            .size => @intCast(self.typeSizeBytes(ty)),
            .alignment => @intCast(self.typeAlignBytes(ty)),
        };
    }

    /// An `inline for` capture's aliased element re-rooted under a member read,
    /// so `field.type` reads as `@typeInfo(T).<kind>.fields[<i>].type` wherever
    /// a name-rooted chain would otherwise be looked up. The value grammar
    /// builds a field access and the type grammar joins the path into one
    /// dotted name; both spell the same read. Null when the root names no
    /// aliasing capture.
    pub fn aliasedFieldAccess(self: *Lowering, node: *const Node) ?*const Node {
        var root: []const u8 = undefined;
        var member: []const u8 = undefined;
        var member_is_raw: bool = undefined;
        switch (node.data) {
            .field_access => |fa| {
                if (fa.object.data != .identifier) return null;
                root = fa.object.data.identifier.name;
                member = fa.field;
                member_is_raw = fa.field_is_raw;
            },
            .type_expr => |te| {
                const dot = std.mem.indexOfScalar(u8, te.name, '.') orelse return null;
                root = te.name[0..dot];
                member = te.name[dot + 1 ..];
                member_is_raw = te.is_raw;
                if (std.mem.indexOfScalar(u8, member, '.') != null) return null;
            },
            else => return null,
        }
        const scope = self.scope orelse return null;
        const binding = scope.lookup(root) orelse return null;
        const alias = binding.alias_node orelse return null;
        const rerooted = self.alloc.create(Node) catch return null;
        rerooted.* = .{ .span = node.span, .data = .{ .field_access = .{ .object = alias, .field = member, .field_is_raw = member_is_raw } } };
        return rerooted;
    }

    /// Fold `@typeInfo(T).struct.fields.len` / `.enum.fields.len` to the
    /// reflected member count. The projected variant must be the one
    /// `@typeInfo` reflects `T` into: a mismatched kind is a wrong-variant
    /// read, not a count, so it stays unfolded and takes the ordinary error path.
    pub fn evalConstFieldAccessInt(self: *Lowering, node: *const Node) ?i64 {
        const count = switch (node.data) {
            .field_access => |f| f,
            else => return null,
        };
        if (!std.mem.eql(u8, count.field, "len")) return self.reflectedMemberInt(node);
        const list = type_bridge.typeInfoFields(count.object) orelse return null;
        // A runtime Type arg is no compile-time integer, and `resolveTypeArg`
        // would emit a spurious "unresolved type" from this SPECULATIVE fold.
        if (!self.isStaticTypeArg(list.type_arg)) return null;
        const ty = self.resolveTypeArg(list.type_arg);
        if (ty == .unresolved) return null;
        const n = self.module.types.memberCount(ty) orelse return null;
        const reflected = lower_generic.reflectedFields(&self.module.types, ty) orelse return null;
        if (!std.mem.eql(u8, list.kind, reflected.kind)) return null;
        return n;
    }

    /// A reflected member record's integer — the `.index` and `.offset` of
    /// `@typeInfo(T).struct.fields[i]`, the `.value` of
    /// `@typeInfo(T).enum.fields[i]` — spelled as the projection or through an
    /// `inline for` cursor over the member list.
    fn reflectedMemberInt(self: *Lowering, node: *const Node) ?i64 {
        const p = type_bridge.typeInfoProjection(self.aliasedFieldAccess(node) orelse node) orelse return null;
        if (!self.isStaticTypeArg(p.type_arg)) return null;
        const ty = self.resolveTypeArg(p.type_arg);
        if (ty == .unresolved) return null;
        const reflected = lower_generic.reflectedFields(&self.module.types, ty) orelse return null;
        if (!std.mem.eql(u8, p.kind, reflected.kind)) return null;
        const idx = self.evalComptimeInt(p.index) orelse return null;
        if (idx < 0 or idx >= (self.module.types.memberCount(ty) orelse 0)) return null;
        if (std.mem.eql(u8, p.kind, "struct")) {
            if (std.mem.eql(u8, p.member, "index")) return idx;
            if (std.mem.eql(u8, p.member, "offset")) return @intCast(self.module.types.memberOffsetBytes(ty, idx) orelse return null);
            return null;
        }
        if (!std.mem.eql(u8, p.member, "value")) return null;
        const e = self.module.types.get(ty).@"enum";
        if (e.values) |vals| return vals[@intCast(idx)];
        return idx;
    }

    /// Pack-length leaf for the shared integer-expression evaluator: a pack
    /// name's monomorphised arity (e.g. an `inline for 0..xs.len` bound).
    /// Resolves through `pack_param_count`, which is populated when a comptime
    /// call binds a pack name. A name with no active pack binding is not a
    /// compile-time integer leaf here → null.
    pub fn lookupPackLen(self: *Lowering, name: []const u8) ?i64 {
        if (self.pack_param_count) |ppc| {
            if (ppc.get(name)) |n| return @intCast(n);
        }
        return null;
    }

    pub fn lookupFloatName(self: *Lowering, name: []const u8) ?f64 {
        if (self.scope) |scope| {
            const scoped = scope.lookupBoundary(name);
            const constant_owner = scoped.constantOwner();
            if (scoped.crossed != .none and constant_owner == null) return null;
            if (scoped.binding) |binding| {
                if (!binding.isConstant()) return null;
                if (binding.untyped_integer) |v| return @floatFromInt(v);
                if (constant_owner) |owner| return switch (self.builder.refOpIn(owner, binding.ref) orelse return null) {
                    .const_float => |v| v,
                    .const_int => |v| @floatFromInt(v),
                    else => null,
                };
                if (self.builder.constFloatInfo(binding.ref)) |info| return info.value;
                if (self.foldedInt(binding.ref)) |v| return @floatFromInt(v);
                return null;
            }
        }
        return self.foldSourceConstFloat(name, self.module_const_frame);
    }

    pub fn nameIsFloatTyped(self: *Lowering, name: []const u8) bool {
        if (self.scope) |scope| {
            const scoped = scope.lookupBoundary(name);
            if (scoped.crossed != .none and scoped.constantOwner() == null) return false;
            if (scoped.binding) |binding| return isFloat(binding.ty);
        }
        return self.sourceConstIsFloatTyped(name, self.module_const_frame);
    }

    pub fn lookupConstAggLen(self: *Lowering, name: []const u8) ?i64 {
        return self.foldConstAggLen(name, self.module_const_frame, self.module_const_frame != null);
    }
    pub fn lookupConstArrayElem(self: *Lowering, name: []const u8, idx: i64, span: ?ast.Span) ?i128 {
        return self.foldConstArrayElem(name, idx, span, self.module_const_frame);
    }
    pub fn lookupConstStructField(self: *Lowering, name: []const u8, field: []const u8, span: ?ast.Span) ?i128 {
        if (self.foldComptimeStructField(name, field)) |v| return v;
        return self.foldConstStructField(name, field, span, self.module_const_frame);
    }
    /// Qualified-import-member const leaf (`m.CAP`) for the shared
    /// dimension evaluator — resolves the namespace alias `ns` to its target
    /// module and folds its `field` const there.
    pub fn lookupQualifiedConst(self: *Lowering, ns: []const u8, field: []const u8) ?i128 {
        return self.foldQualifiedConstInt(ns, field, self.module_const_frame);
    }
    pub fn lookupQualifiedConstFloat(self: *Lowering, ns: []const u8, field: []const u8) ?f64 {
        return self.foldQualifiedConstFloat(ns, field, self.module_const_frame);
    }
    pub fn qualifiedNameIsFloatTyped(self: *Lowering, ns: []const u8, field: []const u8) bool {
        return self.qualifiedConstIsFloatTyped(ns, field, self.module_const_frame);
    }
    pub fn lookupQualifiedConstNode(self: *Lowering, node: *const Node) ?i128 {
        return self.foldQualifiedConstNodeInt(node, self.module_const_frame);
    }
    pub fn lookupQualifiedConstNodeFloat(self: *Lowering, node: *const Node) ?f64 {
        return self.foldQualifiedConstNodeFloat(node, self.module_const_frame);
    }
    pub fn qualifiedNodeIsFloatTyped(self: *Lowering, node: *const Node) bool {
        return self.qualifiedConstNodeIsFloatTyped(node, self.module_const_frame);
    }

    /// The type a proved namespace selection names, selected in the TARGET
    /// module's own visibility context so the leaf is judged by that module. A
    /// refusal is reported at `span`, which belongs to the referencing source.
    pub fn selectedMemberType(self: *Lowering, sel: QualifiedMember, is_raw: bool, span: ?ast.Span) TypeId {
        const saved = self.lexicalContext();
        self.setAuthorContext(sel.author.id);
        const from = self.current_source_file orelse {
            defer self.restoreLexicalContext(saved);
            return self.typeResolver().resolveName(sel.member, is_raw);
        };
        const leaf = self.selectNominalLeaf(sel.member, self.environmentForSource(from).?, is_raw);
        self.restoreLexicalContext(saved);
        return self.nominalLeafType(sel.member, leaf, from, span);
    }

    /// The type a namespaced spelling (`ns.Leaf`) names, selected without
    /// resolving it, so a miss mints no type and diagnoses nothing.
    pub fn namespacedLeafTypeFrom(self: *Lowering, name: []const u8, leaf_is_raw: bool, from: []const u8) ?TypeId {
        const sel = switch (self.qualifiedMemberVerdictFrom(name, from)) {
            .selected => |s| s,
            else => return null,
        };
        const leaf = switch (self.selectNominalLeaf(sel.member, self.program_index.declaration(sel.author.id).environment.?, leaf_is_raw)) {
            .resolved => |t| t,
            else => return null,
        };
        return if (leaf.isBuiltin()) null else leaf;
    }

    pub fn namespacedLeafType(self: *Lowering, name: []const u8, leaf_is_raw: bool) ?TypeId {
        const from = self.current_source_file orelse self.main_file orelse return null;
        return self.namespacedLeafTypeFrom(name, leaf_is_raw, from);
    }

    pub fn namespacedErrorSetTypeFrom(self: *Lowering, name: []const u8, from: []const u8) ?TypeId {
        const leaf = self.namespacedLeafTypeFrom(name, false, from) orelse return null;
        return if (self.module.types.get(leaf) == .@"error") leaf else null;
    }

    pub fn namespacedErrorSetType(self: *Lowering, name: []const u8) ?TypeId {
        const from = self.current_source_file orelse self.main_file orelse return null;
        return self.namespacedErrorSetTypeFrom(name, from);
    }

    /// A DOTTED type reference, in either spelling: a dotted `type_expr` name
    /// (`x : m.Cfg`) or the `field_access` chain a literal head carries
    /// (`m.Cfg{...}`). Proves every namespace edge and pins the leaf to the exact
    /// terminal target — `resolveNominalLeaf("m.Cfg")` treats the whole dotted
    /// string as a bare leaf and fabricates an empty `{}` stub named "m.Cfg".
    /// Null means the prefix is an alias this source cannot select; the caller
    /// falls back to bare-leaf resolution of the whole dotted name, which is how
    /// a c_import- or library-qualified type registered under exactly that
    /// dotted name resolves.
    fn resolveDottedType(self: *Lowering, name: []const u8, prefix_is_raw: bool, leaf_is_raw: bool, span: ast.Span) ?TypeId {
        const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
        switch (self.qualifiedMemberVerdict(name)) {
            .selected => |sel| return self.selectedMemberType(sel, leaf_is_raw, span),
            .missing => |m| {
                if (self.namespaceMissWaits(m)) return .unresolved;
                if (self.diagnostics) |d|
                    d.addFmt(.err, span, "namespace '{s}' has no member '{s}'", .{ m.namespace, m.member });
                return .unresolved;
            },
            .ambiguous => |alias| {
                if (self.diagnostics) |d|
                    alias.diagnose(d, span);
                return .unresolved;
            },
            .not_qualified => {},
        }
        // A dotted reference whose prefix is NOT a namespace alias is the only
        // remaining qualified form, and sx has no `Type.NestedType` access: this
        // is a VALUE field access (`g.a` where `g` is a value, `Holder.Missing`
        // where `Holder` is a type) sitting in a type position. Rejecting it here
        // is what keeps `resolveNominalLeaf` from fabricating a zero-field `{}`
        // stub that ships to codegen as a real type. A registered dotted type is
        // honored first, so a name that resolves to a real type is never rejected.
        const prefix = name[0..dot];
        if (self.aliasDeclaredAnywhere(prefix)) return null;
        const sid = self.module.types.internString(name);
        if (self.module.types.findByName(sid)) |tid| {
            const info = self.module.types.get(tid);
            const is_empty_stub = info == .@"struct" and info.@"struct".fields.len == 0;
            if (!is_empty_stub) return tid;
        }
        if (self.diagnostics) |d| {
            const ambiguous = if (self.current_source_file orelse self.main_file) |from|
                self.selectNominalLeaf(prefix, self.environmentForSource(from).?, prefix_is_raw) == .ambiguous
            else
                false;
            if (ambiguous)
                d.addFmt(.err, span, "type '{s}' is ambiguous: it is declared in multiple flat-imported modules; qualify the reference or remove the duplicate import", .{prefix})
            else
                d.addFmt(.err, span, "expected a type, found a value '{s}' in type position", .{name});
        }
        return .unresolved;
    }

    /// Diagnose a terminator the element type has no value for: outside an
    /// integer element's range, or an element type with no numeric values at
    /// all. The type is still interned, so lowering continues and surfaces
    /// further errors.
    pub fn checkTerminatorFits(self: *Lowering, node: *const Node, ty: TypeId) void {
        if (ty.isBuiltin()) return;
        const elem: TypeId, const x: i64 = switch (self.module.types.get(ty)) {
            .array => |a| .{ a.element, a.sentinel orelse return },
            .slice => |sl| .{ sl.element, sl.sentinel orelse return },
            .many_pointer => |p| .{ p.element, p.sentinel orelse return },
            else => return,
        };
        if (isFloat(elem)) return;
        const d = self.diagnostics orelse return;
        if (self.module.types.integerLayout(elem)) |layout| {
            // A parsed terminator is a non-negative `i64`, so every 64-bit
            // element holds it.
            if (layout.width >= 64) return;
            const min = layout.limit(false);
            const max = layout.limit(true);
            if (x >= min and x <= max) return;
            d.addFmt(.err, node.span, "terminator {} does not fit in '{s}' (range {}..{})", .{ x, self.formatTypeName(elem), min, max });
            return;
        }
        d.addFmt(.err, node.span, "'{s}' has no terminator value; a terminated type's element is an integer or float type", .{self.formatTypeName(elem)});
    }

    /// A composed channel `!(E | IoErr)` with an operand that names a bound
    /// type parameter: that operand gives the members of the set `E` holds.
    /// A bound open channel has no static member set, so the composition is
    /// that channel, the dynamic one when an operand holds it.
    /// Null when no operand is bound, or another operand names no error set.
    fn resolveComposedChannelWithBindings(self: *Lowering, ete: *const ast.ErrorTypeExpr, span: ast.Span) ?TypeId {
        const tb = if (self.type_bindings) |*b| b else return null;
        if (ete.operands.len < 2) return null;
        for (ete.operands) |op| {
            if (tb.contains(op)) break;
        } else return null;
        const table = &self.module.types;
        var members = std.ArrayList(u32).empty;
        defer members.deinit(table.alloc);
        var open: ?TypeId = null;
        for (ete.operands) |op| {
            const bound = tb.get(op) orelse {
                if (!type_bridge.channelOperandMembers(op, table, self, &members)) return null;
                continue;
            };
            if (bound == .unresolved) return .unresolved;
            if (bound.isBuiltin() or table.get(bound) != .@"error") {
                if (self.diagnostics) |d| {
                    const id = d.addFmtId(.err, span, "expected an error set after '!', found type '{s}'", .{self.formatTypeName(bound)});
                    self.noteOpenSetInstantiation(d, id);
                }
                return .unresolved;
            }
            if (self.channelIsOpen(bound)) {
                if (open == null or self.channelIsDyn(bound)) open = bound;
                continue;
            }
            members.appendSlice(table.alloc, table.get(bound).@"error".tags) catch unreachable;
        }
        return open orelse table.errorSetType(.empty, members.items);
    }

    /// Reports an `@abi(.win64)` at `span` on a target that is not x86-64.
    pub fn refuseWin64OffX86_64(self: *Lowering, span: ast.Span) void {
        const tc = self.target_config orelse return;
        if (tc.isX86_64()) return;
        if (self.diagnostics) |d| d.addFmt(.err, span, "'@abi(.win64)' is the Microsoft x64 convention, and the target is not x86-64", .{});
    }

    /// Reports the `@abi(.win64)` of the function `fd` on a target that is not
    /// x86-64.
    pub fn refuseWin64Function(self: *Lowering, fd: *const ast.FnDecl) void {
        if (fd.abi == .win64) self.refuseWin64OffX86_64(if (fd.name_span.end > 0) fd.name_span else fd.body.span);
    }

    /// Resolve a type node, checking type_bindings first for generic type params.
    pub fn resolveTypeWithBindings(self: *Lowering, node: *const Node) TypeId {
        const saved_context = self.lexicalContext();
        defer self.restoreLexicalContext(saved_context);
        if (node.lexical_block != null) self.setDeclarationContext(node);
        _ = self.enterSignatureView(node);
        // Prefix `*` in a type position: the value grammar parses `*T` as an
        // address_of unary (one glyph, kind-resolved), so type-position
        // consumers (@sizeOf, Type args, typed-literal heads) unwrap it here:
        // `*T` → ptrTo(T), recursively for `**T`.
        if (node.data == .unary_op and node.data.unary_op.op == .address_of) {
            const inner = self.resolveTypeWithBindings(node.data.unary_op.operand);
            if (inner == .unresolved) return .unresolved;
            return self.module.types.ptrTo(inner);
        }
        if (self.inferring_decl != null and lower_returns.namesOpenBinder(self, node)) return .unresolved;
        // Pack-index in a type position: `$<pack>[<lit>]` resolves to the
        // i-th element type of the active pack binding — what parametric
        // trampoline bodies (`(*void, $args[0]) -> $args[1]`) in stdlib's
        // generic Into(Block) impl are spelled with. OOB indices / a missing
        // binding emit a diagnostic and return the `.unresolved` sentinel —
        // never a plausible `.i64`, which would silently fabricate an 8-byte int.
        if (node.data == .pack_index_type_expr) {
            const pi = node.data.pack_index_type_expr;
            if (self.pack_arg_types) |pat| {
                if (pat.get(pi.pack_name)) |arg_tys| {
                    if (pi.index < arg_tys.len) return arg_tys[pi.index];
                    if (self.diagnostics) |diags| {
                        diags.addFmt(.err, node.span, "pack-index type ${s}[{}] out of bounds: '{s}' has {} element{s}", .{
                            pi.pack_name,                                                        pi.index, pi.pack_name, arg_tys.len,
                            if (arg_tys.len == 1) @as([]const u8, "") else @as([]const u8, "s"),
                        });
                    }
                    return .unresolved;
                }
            }
            if (self.diagnostics) |diags| {
                diags.addFmt(.err, node.span, "pack-index type ${s}[{}] used outside an active pack binding", .{
                    pi.pack_name, pi.index,
                });
            }
            return .unresolved;
        }
        // Bare `$<name>` in a type position. The parser tags EVERY `$name`
        // expression as `comptime_pack_ref` — including a single-type generic
        // binding (`$R: Type` in `Closure(..$args) -> $R`), which is NOT a
        // value pack. Such a binding lives in `type_bindings`; resolve it the
        // same way `resolveTypeArg` does (so `Box($R)` / `@sizeOf(Box($R))` /
        // a bare `-> $R` return inside a pack-fn mono resolve `$R` to its bound
        // TypeId). Without this arm the node fell through to the catch-all
        // `else` → `type_bridge` → `.unresolved` → an LLVM-emission panic.
        // A name that is genuinely a value PACK (no single-type
        // binding) used where one type is required is a real error — diagnose
        // it, never silently fabricate a default type.
        if (node.data == .comptime_pack_ref) {
            const cpr = node.data.comptime_pack_ref;
            if (self.type_bindings) |tb| {
                if (tb.get(cpr.pack_name)) |ty| return ty;
            }
            if (self.diagnostics) |diags| {
                diags.addFmt(.err, node.span, "pack '{s}' used where a single type is required", .{cpr.pack_name});
            }
            return .unresolved;
        }
        // `*Self` substitution inside runtime-class member declarations
        // — both runtime and sx-defined — resolves to the class's own
        // 0-field stub struct (i.e. the opaque Obj-C pointer type).
        // This matches the Obj-C idiom where `self` IS the object.
        // `self.field` access on sx-defined classes is rewritten by
        // lowerFieldAccess to go through the `__sx_state` ivar
        // (object_getIvar + struct_gep) when needed.
        if (node.data == .type_expr and node.data.type_expr.namesSelf()) {
            if (self.current_runtime_class) |fcd| {
                if (fcd.runtime == .objc_class or fcd.runtime == .objc_protocol) {
                    return self.runtimeClassStructType(fcd);
                }
            }
        }
        if (self.aliasedFieldAccess(node)) |aliased| return self.resolveTypeWithBindings(aliased);
        // A `@typeInfo`-rooted chain either spells the reflected member
        // projection or names no type; every other shape would fall through to
        // `type_bridge`'s silent `.unresolved` and panic at LLVM emission.
        if (type_bridge.typeInfoRooted(node))
            return self.resolveTypeInfoMemberType(node) orelse self.refuseTypeInfoProjection(node);
        // Expression-form dotted type (`m.Cfg{...}`).
        if (node.data == .field_access) {
            if (self.qualifiedTypeName(node)) |qname| {
                defer self.alloc.free(qname);
                const fa = node.data.field_access;
                const prefix_is_raw = switch (fa.object.data) {
                    .identifier => |id| id.is_raw,
                    .field_access => |object| object.field_is_raw,
                    else => unreachable,
                };
                if (self.resolveDottedType(qname, prefix_is_raw, fa.field_is_raw, node.span)) |t| return t;
                return self.resolveNominalLeaf(qname, fa.field_is_raw, node.span);
            }
        }
        // A parenthesized type-list element (`-> (T, !)`, `-> (A, B)`) must
        // denote a TYPE; a VALUE-literal element — e.g. the `1` in `-> (i32, 1)`
        // — is a user error. Diagnose it BEFORE `resolveCompound` would intern
        // a product carrying an `.unresolved` field. Only the unambiguous value
        // literals are rejected: an `error_type_expr` element, names, and the
        // structural type shapes are all legitimate.
        if (node.data == .tuple_type_expr) {
            for (node.data.tuple_type_expr.field_types) |ft| {
                const probe = if (ft.data == .unary_op and ft.data.unary_op.op == .negate)
                    ft.data.unary_op.operand
                else
                    ft;
                switch (probe.data) {
                    .int_literal,
                    .float_literal,
                    .string_literal,
                    .bool_literal,
                    .char_literal,
                    .null_literal,
                    => {
                        if (self.diagnostics) |diags| {
                            diags.addFmt(.err, ft.span, "parenthesized type-list element is not a type (found `{s}`)", .{@tagName(probe.data)});
                        }
                        return .unresolved;
                    },
                    else => {},
                }
            }
        }
        // An enum literal is a CHOICE a compiler-formed constructor reads
        // (`@int(N, .signed)`), never a type. Every other type position that
        // receives one would fall through to `type_bridge`'s silent
        // `.unresolved` and panic at LLVM emission.
        if (node.data == .enum_literal) {
            if (self.diagnostics) |d|
                d.addFmt(.err, node.span, "'.{s}' is a choice, not a type", .{node.data.enum_literal.name});
            return .unresolved;
        }
        // Structural type shapes — `*T`, `[*]T`, `[]T`, `?T`, `[N]T`, functions,
        // PLAIN closures, and parenthesized type lists — are owned by
        // `TypeResolver.resolveCompound`. Element types recurse through
        // the full stateful resolver (`resolveInner` → here) so generic structs
        // / bindings keep their resolution. resolveCompound returns null only
        // for the pack-shaped forms (`Closure(..p)`, spread tuples) below.
        if (node.data == .function_type_expr and node.data.function_type_expr.abi == .win64) self.refuseWin64OffX86_64(node.span);
        if (TypeResolver.resolveCompound(&self.module.types, node, self)) |t| {
            self.checkTerminatorFits(node, t);
            return t;
        }
        // Generic type-param binding (`$T`, or a bare return-type `T` without
        // the `$` prefix) — owned by TypeResolver via the explicit ResolveEnv.
        if (TypeResolver.resolveBinding(node, self.resolveEnv())) |t| {
            if (node.data == .error_type_expr and t != .unresolved and self.module.types.get(t) != .@"error") {
                if (self.diagnostics) |d| {
                    const id = d.addFmtId(.err, node.span, "expected an error set after '!', found type '{s}'", .{self.formatTypeName(t)});
                    self.noteOpenSetInstantiation(d, id);
                }
                return .unresolved;
            }
            return t;
        }
        if (node.data == .error_type_expr) {
            if (self.resolveComposedChannelWithBindings(&node.data.error_type_expr, node.span)) |t| return t;
        }
        // Even without active type_bindings, handle parameterized types with struct templates
        if (node.data == .parameterized_type_expr) {
            return self.resolveParameterizedWithBindings(&node.data.parameterized_type_expr, node.span);
        }
        if (node.data == .call) {
            return self.resolveTypeCallWithBindings(&node.data.call);
        }
        // Plain structural shapes were handled by resolveCompound above. What
        // reaches here is the PACK-shaped subset, owned by `PackResolver`
        // (packs.zig): pack-shaped `Closure(..p)` and spread tuples. (Functions
        // are never pack-shaped at the type level — resolveCompound owns them
        // all, so there is no function arm here.)
        switch (node.data) {
            .closure_type_expr => |ct| {
                return self.packResolver().resolveClosureTypeWithBindings(&ct);
            },
            .tuple_type_expr => |tt| {
                return self.packResolver().resolveTupleTypeWithBindings(&tt);
            },
            // `(..$Ts)` in a type position (e.g. a struct field) parses as a
            // tuple LITERAL whose elements include a pack spread; PackResolver
            // expands it (returns null when no spread, so we fall through).
            .tuple_literal => |tl| {
                if (self.packResolver().resolveTupleLiteralType(&tl)) |t| return t;
            },
            else => {},
        }
        // An unbound generic type param (`$R` with no active binding) must not
        // fabricate an empty-struct stub — that surfaces as `R{}` downstream.
        // Return `.unresolved` so callers (e.g. lambda return-type inference,
        // call-site `$R` inference) treat it as not-yet-known.
        if (node.data == .error_type_expr and node.data.error_type_expr.binder) return .unresolved;
        if (node.data == .type_expr and node.data.type_expr.is_generic) {
            // A VALUE param (`$N: u32`) named in a TYPE position is a
            // compile-time integer, so `resolveBinding` above found no TYPE
            // binding. In the MAIN file `UnknownTypeChecker` owns this
            // diagnostic and halts before codegen; an IMPORTED declaration is
            // checker-trusted and resolves in its own source context, so this
            // leaf is its sole guard. A genuinely-unbound type param (`$R`, no
            // value binding) stays a silent `.unresolved`.
            const nm = node.data.type_expr.name;
            const bound_value = (if (self.comptime_value_bindings) |cvb| cvb.contains(nm) else false) or
                (if (self.comptime_param_nodes) |cpn| cpn.contains(nm) else false);
            if (bound_value) {
                const is_main = if (self.main_file) |mf|
                    (if (self.current_source_file) |csf| std.mem.eql(u8, csf, mf) else true)
                else
                    true;
                if (!is_main) {
                    if (self.diagnostics) |d|
                        d.addFmt(.err, node.span, "'{s}' is a value parameter, not a type", .{nm});
                }
            }
            return .unresolved;
        }
        // Bare type names resolve through the source-aware `selectNominalLeaf`
        // the nominal author is selected over the ONE graph-walk collector
        // and resolved against the source-keyed caches, not the global
        // `findByName` first-match / global alias map. Other node kinds (inline
        // type decls, error types) route through type_bridge, which reads the
        // global compat maps.
        switch (node.data) {
            .type_expr => |te| {
                const prefix_is_raw = if (te.qualifier_is_raw.len > 0) te.qualifier_is_raw[te.qualifier_is_raw.len - 1] else false;
                if (self.resolveDottedType(te.name, prefix_is_raw, te.is_raw, node.span)) |t| return t;
                return self.resolveNominalLeaf(te.name, te.is_raw, node.span);
            },
            .identifier => |id| return self.resolveNominalLeaf(id.name, id.is_raw, node.span),
            // A non-spread tuple literal in a type position is a tuple-type
            // literal (`(i32, i32)`); validate its elements are types and reject
            // non-type elements loudly.
            .tuple_literal => return self.resolveTupleLiteralTypeArg(node),
            // Inline type declarations used as a field type (`x: enum { ... }`,
            // `x: struct { ... }`, `x: union { ... }`): build their bodies with
            // THIS lowering as the `inner` recursion hook, so a payload / field
            // type NAME resolves in the enclosing module's visibility context —
            // the SAME own-wins-over-namespaced rule the top-level registration
            // uses. Delegating to the flat `else` below
            // dropped `self`, leaving inline-decl payloads on the global
            // `findByName` first-match.
            .enum_decl => {
                const ty = type_bridge.resolveInlineEnum(&node.data.enum_decl, &self.module.types, self);
                if (ty != .unresolved) {
                    self.refuseIllegalElseMember(&node.data.enum_decl, self.module.types.get(ty).@"enum");
                    self.refuseIllegalTags(&node.data.enum_decl, self.module.types.get(ty).@"enum");
                }
                return ty;
            },
            .struct_decl => return type_bridge.resolveInlineStruct(&node.data.struct_decl, &self.module.types, self),
            .union_decl => return type_bridge.resolveInlineUnion(&node.data.union_decl, &self.module.types, self),
            // A NAMED error-set reference (`!Named`) resolves its name through
            // `self` (visibility-aware) too; the bare `!` inferred set has no name
            // to shadow. `error_set_decl` is NOT in this switch: it interns only
            // member names, resolving no type names, so it stays on the flat
            // `else`.
            .error_type_expr => return type_bridge.resolveErrorType(&node.data.error_type_expr, &self.module.types, self),
            else => return type_bridge.resolveAstType(node, &self.module.types, &self.program_index),
        }
    }

    /// Bind a `PackResolver` to this Lowering for pack-aware TYPE-position
    /// resolution (`Closure(..p)` / `(Params...) -> R` / `(..xs)` tuples and
    /// their `..xs.T` projections). That logic lives in `packs.zig`.
    pub fn packResolver(self: *Lowering) PackResolver {
        return .{ .l = self };
    }

    /// Resolve a `@Vector(N, T)` lane count to a positive compile-time integer
    /// through the shared `program_index.foldDimU32` folder (min 1) — so a literal
    /// (`@Vector(4, f32)`), a module/generic const (`@Vector(N, f32)`), and a const
    /// expression (`@Vector(M + 1, f32)`) all resolve identically, and the i64→u32
    /// narrowing is range-checked (an oversized lane diagnoses instead of
    /// panicking). A non-const lane (`@Vector(get(), f32)`) or a
    /// non-positive one emits a clean diagnostic and returns null; the caller
    /// yields `.unresolved` rather than fabricating a `<0 x float>` lane count
    /// that crashes LLVM verification.
    pub fn resolveVectorLane(self: *Lowering, lane_node: *const Node) ?u32 {
        switch (program_index_mod.foldDimU32(lane_node, self, 1)) {
            .ok => |n| return n,
            .too_large => |v| {
                if (self.diagnostics) |d|
                    d.addFmt(.err, lane_node.span, "@Vector lane count {} does not fit in u32", .{v});
                return null;
            },
            .non_integral_float => |v| {
                if (self.diagnostics) |d|
                    d.addFmt(.err, lane_node.span, "@Vector lane count must be an integer, but '{d}' is a non-integral float", .{v});
                return null;
            },
            .not_const, .below_min => {
                if (self.diagnostics) |d|
                    d.addFmt(.err, lane_node.span, "@Vector lane count must be a positive compile-time integer constant", .{});
                return null;
            },
        }
    }

    /// Infer the type of an expression from its AST node (used for untyped var decls).
    pub fn inferExprType(self: *Lowering, node: *const Node) TypeId {
        const authored_default = self.authored_call_defaults.get(node);
        const saved_source = self.lexicalContext();
        defer self.restoreLexicalContext(saved_source);
        const substitution: ?SubstitutionPin = if (authored_default) |dflt| .enter(self, dflt.substitution) else null;
        defer if (substitution) |pin| pin.restore();
        if (authored_default) |dflt| {
            self.setCurrentEnvironment(dflt.environment);
            if (node.lexical_block != null) self.setDeclarationContext(node);
        } else if (self.writer_types.get(node)) |written| self.enterTypeView(written);
        return switch (node.data) {
            .call => |*c| self.callResolver().resultType(c),
            // Settling is the shared routine's other caller: a type question
            // asked before the node lowers answers off the settled reading.
            .juxtaposition => blk: {
                self.settleJuxtaposition(node);
                break :blk self.inferExprType(node);
            },
            else => self.exprTyper().inferType(node),
        };
    }

    pub fn exprTyper(self: *Lowering) ExprTyper {
        return .{ .l = self };
    }

    pub fn callResolver(self: *Lowering) CallResolver {
        return .{ .l = self };
    }

    /// A `Resolver` facade over the borrowed import facts. Cheap
    /// by-value; `collectVisibleAuthors`'s `AuthorSet.flat` slice is backed by
    /// `self.alloc` and owned by the caller (`selectCallableAuthor` frees it).
    pub fn resolver(self: *Lowering) resolver_mod.Resolver {
        var result = resolver_mod.Resolver.init(&self.program_index, self.alloc);
        result.context = if (self.current_environment) |env| self.lookupContext(env) else null;
        return result;
    }

    pub fn genericResolver(self: *Lowering) GenericResolver {
        return .{ .l = self };
    }

    pub fn protocolResolver(self: *Lowering) ProtocolResolver {
        return .{ .l = self };
    }

    pub fn coercionResolver(self: *Lowering) CoercionResolver {
        return .{ .l = self };
    }

    pub fn errorAnalysis(self: *Lowering) ErrorAnalysis {
        return .{ .l = self };
    }

    pub fn errorFlow(self: *Lowering) ErrorFlow {
        return .{ .l = self };
    }

    pub fn objc(self: *Lowering) ObjcLowering {
        return .{ .l = self };
    }

    /// Check if a name refers to a known type (primitive or registered struct/enum/union).
    /// Used to distinguish type-as-value (silent placeholder) from genuinely unresolved names.
    pub fn isKnownTypeName(self: *Lowering, name: []const u8) bool {
        if (type_bridge.resolveTypePrimitive(name) != null) return true;
        if (self.type_bindings) |bindings| {
            if (bindings.get(name) != null) return true;
        }
        if (self.program_index.lookup(.type_alias, name) != null) return true;
        const name_id = self.module.types.internString(name);
        return self.module.types.findByName(name_id) != null;
    }

    /// The module a node's bare names resolve in, for the span of one
    /// evaluation. A node carrying an explicit `source_file` is one evaluated
    /// outside the module that wrote it — a substituted caller comptime
    /// `$`-arg, or a struct field default reached through a namespace — and
    /// its names belong to THAT module's import edges, not the evaluating
    /// site's. Every evaluator that resolves names off `current_source_file`
    /// brackets its walk with this: `lowerExpr`, and the const folders
    /// (`constExprValue`, `foldComptimeFloatInit`) that run before or instead
    /// of it. A node with no source leaves the ambient module in place, so
    /// this is a no-op on the hot path.
    pub const AuthorScope = struct {
        lowering: *Lowering,
        saved: LexicalContext,
        switched: bool,

        pub fn enter(lowering: *Lowering, node: *const Node) AuthorScope {
            const saved = lowering.lexicalContext();
            var switched = false;
            if (node.lexical_block != null or node.source_file != null) {
                lowering.setDeclarationContext(node);
                switched = true;
            }
            if (lowering.writer_types.get(node)) |written| {
                lowering.enterTypeView(written);
                switched = true;
            } else if (lowering.enterSignatureView(node)) switched = true;
            return .{ .lowering = lowering, .saved = saved, .switched = switched };
        }

        pub fn leave(self: AuthorScope) void {
            if (self.switched) self.lowering.restoreLexicalContext(self.saved);
        }
    };

    pub const LexicalContext = struct {
        source_file: ?[]const u8,
        environment: ?imports_mod.EnvironmentId,
        block: ?imports_mod.LexicalBlockId = null,
        order: ?@import("../name_lookup.zig").Order = null,
        view: TypeView,
    };

    pub fn rangeCursorValue(self: *const Lowering, name: []const u8) ?i64 {
        var cur = self.range_cursor;
        while (cur) |c| : (cur = c.parent) {
            if (std.mem.eql(u8, c.name, name)) return c.value;
        }
        return null;
    }

    pub fn lexicalContext(self: *const Lowering) LexicalContext {
        return .{ .source_file = self.current_source_file, .environment = self.current_environment, .block = self.current_lexical_block, .order = self.current_lookup_order, .view = self.type_view };
    }

    pub fn restoreLexicalContext(self: *Lowering, context: LexicalContext) void {
        self.current_source_file = context.source_file;
        self.current_environment = context.environment;
        self.current_lexical_block = context.block;
        self.current_lookup_order = context.order;
        self.type_view = context.view;
        if (self.diagnostics) |d| d.current_source_file = context.source_file;
    }

    pub fn environmentForSource(self: *Lowering, source: ?[]const u8) ?imports_mod.EnvironmentId {
        const path = source orelse self.current_source_file orelse self.main_file orelse return self.current_environment;
        const table = self.program_index.declarations();
        const root = table.internEnvironment(path, &.{}) catch @panic("out of memory");
        if (self.current_environment) |env| {
            if (std.mem.eql(u8, table.environment(env).source, table.environment(root).source)) return env;
        }
        return root;
    }

    pub fn setCurrentSourceFile(self: *Lowering, source_file: ?[]const u8) void {
        self.restoreLexicalContext(.{
            .source_file = source_file,
            .environment = self.environmentForSource(source_file),
            .block = if (source_file != null and self.current_source_file != null and std.mem.eql(u8, source_file.?, self.current_source_file.?)) self.current_lexical_block else null,
            .view = self.type_view,
        });
    }

    pub fn setCurrentEnvironment(self: *Lowering, environment: ?imports_mod.EnvironmentId) void {
        self.restoreLexicalContext(.{
            .source_file = if (environment) |env| self.program_index.declarations().environment(env).source else null,
            .environment = environment,
            .block = if (environment == self.current_environment) self.current_lexical_block else null,
            .view = self.type_view,
        });
    }

    pub fn lookupContext(self: *Lowering, environment: imports_mod.EnvironmentId) resolver_mod.LookupContext {
        return resolver_mod.normalizeContext(.{ .table = self.program_index.declarations(), .environment = environment, .block = if (environment == self.current_environment) self.current_lexical_block else null, .order = if (environment == self.current_environment) self.current_lookup_order else null });
    }

    pub fn setAuthorContext(self: *Lowering, id: imports_mod.DeclId) void {
        const info = self.program_index.declaration(id);
        self.setCurrentEnvironment(info.environment);
        self.current_lexical_block = info.lexical_block;
        if (info.node) |node| if (node.data == .const_decl or node.data == .spread_decl) {
            if (self.program_index.declarations().written_targets.get(node)) |target| {
                self.current_lookup_order = .{ .source = target.source, .position = target.position };
            }
        };
    }

    pub fn setFunctionContext(self: *Lowering, fd: *const ast.FnDecl) void {
        if (fd.body.lexical_block != null) {
            self.setDeclarationContext(fd.body);
        } else self.setCurrentEnvironment(self.functionEnvironment(fd));
        self.enterTypeView(self.writerTypes(fd));
    }

    /// The innermost local type `name` in view.
    pub fn localTypeInView(self: *const Lowering, name: []const u8) ?LocalType {
        var s: ?*const Scope = self.scope;
        while (s) |sc| : (s = sc.parent) {
            if (self.type_view.floor) |floor| if (sc == floor) break;
            if (sc.type_names.get(name)) |local| return local;
        }
        const captured = self.type_view.captured orelse return null;
        return captured.get(name);
    }

    /// Whether a local type `name` declared in `from` is in view.
    pub fn localTypeDeclared(self: *const Lowering, name: []const u8, from: []const u8) bool {
        const local = self.localTypeInView(name) orelse return false;
        return std.mem.eql(u8, local.source, from);
    }

    /// The local types in view, the innermost declaration of a name winning;
    /// null when there are none.
    pub fn captureLocalTypes(self: *Lowering) ?*const LocalTypes {
        var live: ?*LocalTypes = null;
        var s: ?*const Scope = self.scope;
        while (s) |sc| : (s = sc.parent) {
            if (self.type_view.floor) |floor| if (sc == floor) break;
            var it = sc.type_names.iterator();
            while (it.next()) |e| {
                const view = live orelse blk: {
                    const fresh = self.alloc.create(LocalTypes) catch @panic("out of memory");
                    fresh.* = LocalTypes.init(self.alloc);
                    live = fresh;
                    break :blk fresh;
                };
                const gop = view.getOrPut(e.key_ptr.*) catch @panic("out of memory");
                if (!gop.found_existing) gop.value_ptr.* = e.value_ptr.*;
            }
        }
        const view = live orelse return self.type_view.captured;
        if (self.type_view.captured) |captured| putAbsentLocalTypes(view, captured);
        return view;
    }

    /// The local types a type declaration of the current block resolves under:
    /// the block's declared types, then the rest of the types it declares, then
    /// the local types in view.
    pub fn declarationTypes(self: *Lowering) ?*const LocalTypes {
        const scope = self.scope orelse return self.captureLocalTypes();
        if (self.type_view.floor) |floor| if (scope == floor) return self.captureLocalTypes();
        const view = self.alloc.create(LocalTypes) catch @panic("out of memory");
        view.* = scope.type_names.clone() catch @panic("out of memory");
        putAbsentLocalTypes(view, &scope.block_types);
        if (self.captureLocalTypes()) |in_view| putAbsentLocalTypes(view, in_view);
        return view;
    }

    /// Hide the live scopes from type-name verdicts and see `captured` instead;
    /// scopes pushed afterwards stay in view.
    pub fn enterTypeView(self: *Lowering, captured: ?*const LocalTypes) void {
        self.type_view = .{ .floor = self.scope, .captured = captured };
    }

    /// The local types in view where `writer` is written; null for module-level code.
    pub fn writerTypes(self: *const Lowering, writer: *const anyopaque) ?*const LocalTypes {
        return self.writer_types.get(writer) orelse null;
    }

    /// Enter the view of the declaration whose written signature holds `node`;
    /// false when no signature holds it.
    pub fn enterSignatureView(self: *Lowering, node: *const Node) bool {
        const writer = self.program_index.declarations().signature_writers.get(node) orelse return false;
        self.enterTypeView(self.writerTypes(writer));
        return true;
    }

    pub fn setDeclarationContext(self: *Lowering, node: *const Node) void {
        if (node.lexical_block) |block| {
            self.setCurrentEnvironment(self.program_index.declarations().block(block).environment);
            self.current_lexical_block = block;
            if (node.data == .const_decl or node.data == .spread_decl) {
                if (self.program_index.declarations().written_targets.get(node)) |target| self.current_lookup_order = .{ .source = target.source, .position = target.position };
            }
            return;
        }
        if (self.program_index.declarations().by_node.get(@intFromPtr(node))) |id| {
            self.setAuthorContext(id);
        } else if (imports_mod.rawDeclRefOf(node)) |ref| {
            if (self.program_index.idForRef(ref)) |id| {
                self.setAuthorContext(id);
                return;
            }
            self.setCurrentSourceFile(node.source_file);
        } else self.setCurrentSourceFile(node.source_file);
    }

    pub fn declarationEnvironment(self: *Lowering, ref: imports_mod.RawDeclRef, source: ?[]const u8) ?imports_mod.EnvironmentId {
        if (self.program_index.idForRef(ref)) |id| return self.program_index.declaration(id).environment;
        return self.environmentForSource(source);
    }

    pub fn functionEnvironment(self: *Lowering, fd: *const ast.FnDecl) ?imports_mod.EnvironmentId {
        return self.declarationEnvironment(.{ .fn_decl = fd }, fd.body.source_file);
    }

    /// The name of a function declared in an `@`-rooted scope is its path
    /// (`@comptime.fs.open`): the name of its contract and of its intrinsic
    /// entry. Null for a function of any other scope.
    pub fn atScopedName(self: *Lowering, fd: *const ast.FnDecl) ?[]const u8 {
        const path = self.atScopePath(fd) orelse return null;
        var name: std.ArrayList(u8) = .empty;
        for (path) |part| {
            name.appendSlice(self.alloc, part) catch @panic("out of memory");
            name.append(self.alloc, '.') catch @panic("out of memory");
        }
        name.appendSlice(self.alloc, fd.name) catch @panic("out of memory");
        return name.toOwnedSlice(self.alloc) catch @panic("out of memory");
    }

    fn atScopePath(self: *Lowering, fd: *const ast.FnDecl) ?[]const []const u8 {
        const id = self.program_index.idForRef(.{ .fn_decl = fd }) orelse return null;
        const env = self.program_index.declaration(id).environment orelse return null;
        const path = self.program_index.declarations().environment(env).scope_path;
        if (path.len == 0 or !contracts.isAtName(path[0])) return null;
        return path;
    }

    pub fn isAtScopedFunction(self: *Lowering, fd: *const ast.FnDecl) bool {
        return self.atScopePath(fd) != null;
    }

    /// The intrinsic a getter of an `@`-rooted scope reads
    /// (`active :: () -> bool @get`): `path.name` is its value, and no call
    /// of it exists. Null for a function that is not such a getter.
    pub fn atScopedGetter(self: *Lowering, fd: *const ast.FnDecl) ?*const intrinsics.Entry {
        if (!fd.is_get) return null;
        const entry = intrinsics.find(self.atScopedName(fd) orelse return null, fd.body.source_file) orelse return null;
        return if (entry.arity == 0) entry else null;
    }

    /// Stamp a caller-provided comptime `$`-arg node with the caller's source
    /// file. When the node is later substituted into the (defining-module-pinned)
    /// metaprogram body and lowered, lowerExpr's per-node source switch resolves
    /// its bare names in the CALLER's visibility context — not the callee's — so
    /// a caller-owned helper passed to an imported metaprogram stays visible.
    /// Only stamps a node with no source yet, and only when the caller context
    /// is known; an unknown caller source leaves the node's fall-open intact.
    pub fn stampCallerSource(self: *Lowering, node: *Node) void {
        if (node.source_file != null) return;
        if (self.current_source_file) |src| node.source_file = src;
        self.writer_types.put(node, self.captureLocalTypes()) catch @panic("out of memory");
    }

    pub fn emitError(self: *Lowering, name: []const u8, span: ?ast.Span) Ref {
        if (self.diagnostics) |diags| {
            // The literal message carries the lowering's `current_source_file`
            // and enclosing function name. The diagnostic renderer's
            // `source_file` -> `file:line:col` prefix can drift when a span is
            // offset into one source but the diagnostic falls back to another
            // (e.g. synthetic AST nodes inserted from `@insert` take their
            // span from the call site, not from the string being inserted).
            // Embedding the file + function in the message means a
            // misattributed span can never hide WHERE the lookup actually
            // failed. Setting SX_TRACE_UNRESOLVED=1 also dumps a Zig stack
            // trace at the emit site to surface the calling lowering path.
            const sf = self.current_source_file orelse "<unknown>";
            const fn_name: []const u8 = if (self.builder.cursor.func) |fid|
                self.module.types.getString(self.module.functions.items[@intFromEnum(fid)].name)
            else
                "<top-level>";
            if (std.c.getenv("SX_TRACE_UNRESOLVED") != null) {
                std.debug.print("\n== unresolved '{s}' (in {s} fn {s}) ==\n", .{ name, sf, fn_name });
                std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
            }
            diags.addFmt(.err, span, "unresolved '{s}' (in {s} fn {s})", .{ name, sf, fn_name });
        }
        return self.poison(.unresolved);
    }

    /// A `name` nothing answers: the untaken branch that declares it, else
    /// the unresolved error.
    pub fn emitMiss(self: *Lowering, name: []const u8, span: ?ast.Span, read: NameRead) Ref {
        if (self.diagnoseUntakenBranch(name, span, read)) return self.poison(.unresolved);
        return self.emitError(name, span);
    }

    /// A bare `name` no declaration in the reader's view answers, though one
    /// outside it does: the import advice, then the unresolved error.
    pub fn emitNotVisible(self: *Lowering, name: []const u8, span: ?ast.Span) Ref {
        if (self.diagnoseUntakenBranch(name, span, .bare)) return self.poison(.unresolved);
        if (self.diagnostics) |d| d.addFmt(.err, span, "'{s}' is not visible; @import the module that declares it", .{name});
        return self.emitError(name, span);
    }

    /// A body referenced an ENCLOSING function's local / param / local-const
    /// `name` across a boundary that cannot reach it: a static nested `::`
    /// function, which has no environment at all, or a lambda, whose
    /// environment is exactly the `_{ … }` it wrote. Diagnose loudly and emit a
    /// poison; `hasErrors()` aborts before codegen so the poison
    /// never runs. Deduped per
    /// (function, name): the guard sits at every resolution layer and a
    /// speculative fast path's diagnostic would otherwise repeat when its
    /// null-fallback re-lowers the same identifier through another guard.
    pub fn diagEnclosingLocalRef(self: *Lowering, name: []const u8, span: ?ast.Span, crossed: Scope.Boundary) Ref {
        if (self.diagnostics) |diags| {
            const fn_idx: u32 = if (self.builder.cursor.func) |fid| @intFromEnum(fid) else std.math.maxInt(u32);
            const key = std.fmt.allocPrint(self.alloc, "{d}:{s}", .{ fn_idx, name }) catch name;
            const gop = self.diag_enclosing_seen.getOrPut(key) catch null;
            const first = if (gop) |g| !g.found_existing else true;
            if (first) switch (crossed) {
                .lambda => {
                    const id = diags.addFmtId(.err, span, "'{s}' is not in scope in this lambda body — it reads its parameters and its env, nothing else", .{name});
                    diags.addHelpFmt(id, span, null, "name it in the env: `|…|_{{ {s} }} …`, which is the copy `{s} = {s}`", .{ name, name, name });
                },
                .none, .nested_fn => diags.addFmt(.err, span, "a nested function cannot reference the enclosing local '{s}' — only a closure reaches it, by naming it in its env (`|…|_{{ {s} = {s} }} ...`)", .{ name, name, name }),
                .comptime_eval => diags.addFmt(.err, span, "'{s}' has no value at compile time: it is a runtime value of the enclosing function", .{name}),
            };
        }
        return self.poison(.unresolved);
    }

    /// `sb`, a binding reached across a boundary that cannot reach it, read at
    /// `ty`. A compile-time evaluation reads a recovery value of the enclosing
    /// function as one of its own while the fold awaits, or after an error,
    /// which is its reason.
    pub fn crossedBinding(self: *Lowering, name: []const u8, span: ?ast.Span, sb: Scope.ScopedBinding, ty: TypeId) Ref {
        if (sb.crossed == .comptime_eval) if (sb.owner) |owner| if (self.builder.refOpIn(owner, sb.binding.?.ref)) |op| switch (op) {
            .poison, .awaiting => if (self.expansion.awaiting() or (self.diagnostics != null and self.diagnostics.?.hasErrors())) {
                self.crossed_recoveries += 1;
                return if (op == .awaiting and self.expansion.awaiting()) self.awaiting(ty) else self.poison(ty);
            },
            else => {},
        };
        return self.diagEnclosingLocalRef(name, span, sb.crossed);
    }

    /// Whether `sb` is a local constant reached across a `comptime_eval`
    /// boundary whose value is no recovery value: a site that judges a binding
    /// by its storage judges it as it would in scope.
    pub fn constantAcross(self: *Lowering, sb: Scope.ScopedBinding) bool {
        const owner = sb.constantOwner() orelse return false;
        const op = self.builder.refOpIn(owner, sb.binding.?.ref) orelse return false;
        return op != .poison and op != .awaiting;
    }

    /// `binding`, a local constant of `owner` that a compile-time evaluation
    /// reads across its boundary. A constant value is emitted again in the
    /// evaluation's own function; any other value is a runtime value of
    /// `owner`.
    pub fn crossedConstant(self: *Lowering, name: []const u8, span: ?ast.Span, binding: Binding, owner: FuncId) Ref {
        return self.constantAgain(owner, binding.ref, binding.ty) orelse
            self.crossedBinding(name, span, .{ .binding = binding, .crossed = .comptime_eval, .owner = owner }, binding.ty);
    }

    /// A local constant a return inference binds, read by a compile-time
    /// evaluation: `of`, what it is declared from, lowered under `declared_in`,
    /// the scope it was declared in, across the evaluation's boundary.
    pub fn inferredConstant(self: *Lowering, of: *const ast.Node, declared_in: ?*Scope) Ref {
        var evaluation = Scope.init(self.alloc, declared_in, &self.next_binding_id);
        defer evaluation.deinit();
        evaluation.boundary = .comptime_eval;
        const saved = self.scope;
        defer self.scope = saved;
        self.scope = &evaluation;
        return self.lowerExpr(of);
    }

    /// `ref` of `owner` emitted again at `ty` in the current function, when its
    /// value is a constant: a constant op, a function, a lambda with no env, a
    /// `Closure` whose env is a constant, an aggregate of constants, a module
    /// constant or a read through its address, an operation that reads only the
    /// values of constants, or the call of the `@run` wrapper that computes one.
    pub fn constantAgain(self: *Lowering, owner: FuncId, ref: Ref, ty: TypeId) ?Ref {
        const op = self.builder.refOpIn(owner, ref) orelse return null;
        return switch (op) {
            .struct_init => |si| {
                const fields = self.alloc.alloc(Ref, si.fields.len) catch @panic("out of memory");
                defer self.alloc.free(fields);
                for (si.fields, fields) |field, *again| {
                    const field_ty = self.builder.refTypeIn(owner, field) orelse return null;
                    again.* = self.constantAgain(owner, field, field_ty) orelse return null;
                }
                return self.builder.structInit(fields, ty);
            },
            inline .enum_init, .optional_wrap, .array_to_slice, .add, .sub, .mul, .div, .mod, .neg, .bit_and, .bit_or, .bit_xor, .bit_not, .shl, .shr, .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge, .str_eq, .str_ne, .bool_and, .bool_or, .bool_not, .widen, .narrow, .bitcast, .int_to_float, .float_to_int, .struct_get, .struct_gep, .index_gep, .enum_tag, .enum_payload, .union_get, .index_get, .length, .subslice, .optional_unwrap, .optional_has_value, .optional_coalesce => |operands, tag| {
                var again = operands;
                inline for (std.meta.fields(@TypeOf(operands))) |field| if (field.type == Ref) {
                    const operand = @field(operands, field.name);
                    if (!operand.isNone()) {
                        const operand_ty = self.builder.refTypeIn(owner, operand) orelse return null;
                        @field(again, field.name) = self.constantAgain(owner, operand, operand_ty) orelse return null;
                    }
                };
                return self.builder.emit(@unionInit(inst_mod.Op, @tagName(tag), again), ty);
            },
            .const_int, .const_float, .const_bool, .const_string, .const_null, .const_type, .func_ref => self.builder.emit(op, ty),
            .global_get, .global_addr => |g| if (self.module.globals.items[g.index()].is_const) self.builder.emit(op, ty) else null,
            .closure_create => |cc| {
                if (cc.env.isNone()) return self.builder.emit(op, ty);
                const env_ty = self.builder.refTypeIn(owner, cc.env) orelse return null;
                return self.builder.closureCreate(cc.func, self.constantAgain(owner, cc.env, env_ty) orelse return null, ty);
            },
            .load => |l| {
                // A `|…|_{ }` literal is its env struct, which has no fields.
                if (self.uniqueLambdaOf(ty) != null and self.module.types.get(ty).@"struct".fields.len == 0)
                    return self.builder.load(self.builder.alloca(ty), ty);
                const ptr_ty = self.builder.refTypeIn(owner, l.operand) orelse return null;
                return self.builder.load(self.constantAgain(owner, l.operand, ptr_ty) orelse return null, ty);
            },
            .call => |c| {
                const callee = self.module.getFunction(c.callee);
                if (callee.comptime_role != .run_wrapper) return null;
                const args: []const Ref = if (callee.has_implicit_ctx) self.alloc.dupe(Ref, &.{self.current_ctx_ref}) catch @panic("out of memory") else &.{};
                return self.builder.call(c.callee, args, ty);
            },
            else => null,
        };
    }

    pub fn emitFieldError(self: *Lowering, obj_ty: TypeId, field: []const u8, span: ast.Span) Ref {
        self.reportFieldNotFound(obj_ty, field, span);
        return self.poison(.unresolved);
    }

    pub fn reportFieldNotFound(self: *Lowering, obj_ty: TypeId, field: []const u8, span: ast.Span) void {
        // A field access on an already-`.unresolved` object is USUALLY a
        // cascade from an upstream type-resolution failure that was already
        // diagnosed (e.g. an unresolvable / oversized array dimension) —
        // piling a second "field not found on unresolved" onto the real one is
        // pure noise. But the sentinel's invariant is "never without an
        // accompanying error": when NO diagnostic precedes it, the resolution
        // failure was SILENT (a plan-side inference gap
        // lowered a whole chain to a placeholder zero at run time). Suppress
        // only a genuine cascade; surface a silent one loudly.
        if (obj_ty != .unresolved) {
            if (self.diagnostics) |diags| {
                const ty_name = self.formatTypeName(obj_ty);
                const id = diags.addFmtId(.err, span, "field '{s}' not found on type '{s}'", .{ field, ty_name });
                // An unknown field on the CONTEXT enumerates the program's
                // registered `@context.extend` fields (shared enumeration helper) —
                // covers both `context.typo` reads and `push .{ typo = … }`.
                if (self.module.types.findByName(self.module.types.internString("Context"))) |ctx_ty| {
                    if (obj_ty == ctx_ty) self.noteRegisteredContextFields(id);
                }
            }
        } else if (self.diagnostics) |diags| {
            if (diags.errorCount() == 0) {
                diags.addFmt(.err, span, "cannot access field '{s}': the object expression's type failed to resolve with no prior diagnostic — compiler inference gap; the access would lower to an undefined value (please reduce and file)", .{field});
            }
        }
    }

    /// Get the alloca Ref for an expression, if it's a simple variable reference.
    /// Returns null for complex expressions (field access, function calls, etc.)
    /// An alloca reached only ACROSS a nested-fn boundary is an enclosing
    /// function's storage — dead in this function's SSA context, and the
    /// indexed-read fast path / lvalue helpers dereference it.
    /// Diagnose and return null; every caller's null path lowers the
    /// expression through the identifier machinery, which is boundary-guarded
    /// (the duplicate diagnostic is suppressed via `diag_enclosing_seen`). A
    /// compile-time evaluation's read is left to that machinery, which reads a
    /// recovery value as one.
    pub fn getExprAlloca(self: *Lowering, node: *const Node) ?Ref {
        const name = switch (node.data) {
            .identifier => |id| id.name,
            .type_expr => |te| te.name,
            else => return null,
        };
        if (self.scope) |scope| {
            const sb = scope.lookupBoundary(name);
            if (sb.crossed != .none) {
                if (sb.crossed != .comptime_eval) _ = self.diagEnclosingLocalRef(name, node.span, sb.crossed);
                return null;
            }
            if (sb.binding) |binding| {
                if (binding.is_alloca) return binding.ref;
            }
        }
        return null;
    }

    /// True when `node` is an lvalue chain rooted in real storage — a local
    /// alloca or a module global — reached through field accesses, indexing,
    /// pointer derefs and force-unwraps of optionals, the last addressing the
    /// payload inside the optional. Exactly the shapes `lowerExprAsPtr`
    /// resolves to a genuine address: a by-value SSA binding at the root
    /// (loop/match/catch capture, `::` const) or an rvalue root (call result,
    /// literal) would make its value fallback fire, handing back a VALUE where
    /// the caller expects a pointer — those return false. A comptime pack index
    /// is excluded too: a pack element has no runtime storage.
    pub fn exprHasAddressableStorage(self: *Lowering, node: *const Node) bool {
        switch (node.data) {
            .identifier => |id| {
                if (self.scope) |scope| {
                    const sb = scope.lookupBoundary(id.name);
                    if (sb.crossed != .none) return false;
                    if (sb.binding) |binding| return binding.is_alloca;
                }
                // Global check mirrors `resolveGlobalRef` minus its
                // diagnostics — the ambiguous/not-visible outcomes fall to
                // the value path, which diagnoses them exactly once.
                if (self.lookupGlobal(id.name) == null) return false;
                return switch (self.selectGlobalAuthor(id.name)) {
                    .resolved, .untracked => true,
                    .not_a_global, .ambiguous, .not_visible => false,
                };
            },
            .deref_expr => return true,
            .field_access => |fa| {
                if (self.qualifiedGlobalHasStorage(node)) return true;
                // A multi-letter shuffle is a temporary value, not a slot.
                var obj_ty = self.inferExprType(fa.object);
                if (!obj_ty.isBuiltin() and self.module.types.get(obj_ty) == .pointer)
                    obj_ty = self.module.types.get(obj_ty).pointer.pointee;
                if (self.swizzleRecvOf(obj_ty)) |_| {
                    switch (parseSwizzle(fa.field)) {
                        .ok => |sw| if (sw.len > 1) return false,
                        else => {},
                    }
                }
                return self.exprHasAddressableStorage(fa.object);
            },
            .call => {
                const c = self.fieldCall(node) orelse return false;
                const field = self.fieldProjection(c) orelse return false;
                return self.exprHasAddressableStorage(field.object);
            },
            .index_expr => |ie| return self.packArgNodeAt(&ie) == null and self.exprHasAddressableStorage(ie.object),
            .force_unwrap => |fu| {
                const ty = self.inferExprType(fu.operand);
                return !ty.isBuiltin() and self.module.types.get(ty) == .optional and self.exprHasAddressableStorage(fu.operand);
            },
            else => return false,
        }
    }

    /// Whether `*operand` is the function `operand` names rather than an
    /// address: an identifier of a function type that is no binding and no
    /// global.
    pub fn addressNamesFunction(self: *Lowering, operand: *const Node) bool {
        if (operand.data != .identifier) return false;
        if (self.exprHasAddressableStorage(operand)) return false;
        if (self.scope) |scope| if (scope.lookupBoundary(operand.data.identifier.name).binding != null) return false;
        const ty = self.inferExprType(operand);
        return !ty.isBuiltin() and self.module.types.get(ty) == .function;
    }

    /// Get the element type for a slice/array/vector/many-pointer type. A
    /// non-collection type has no element type — return `.unresolved` (asking
    /// for it is a bug) rather than a plausible `.i64`.
    pub fn getElementType(self: *Lowering, ty: TypeId) TypeId {
        const info = self.module.types.get(ty);
        return switch (info) {
            .slice => |s| s.element,
            .array => |a| a.element,
            .vector => |v| v.element,
            .many_pointer => |p| p.element,
            else => .unresolved,
        };
    }

    /// A `[N:X]T` terminator as a value of the element type.
    pub fn sentinelValue(self: *Lowering, sentinel: i64, elem_ty: TypeId) Ref {
        if (isFloat(elem_ty)) return self.builder.constFloat(types.floatFromInt(sentinel, elem_ty), elem_ty);
        return self.builder.constInt(sentinel, elem_ty);
    }

    /// The length of a container in its own `Len` word. An array's is the
    /// compile-time constant its type states — never its storage, which a
    /// terminator widens by one element.
    pub fn emitLength(self: *Lowering, obj: Ref, obj_ty: TypeId) Ref {
        if (!obj_ty.isBuiltin()) {
            const info = self.module.types.get(obj_ty);
            if (info == .array) return self.builder.constInt(@intCast(info.array.length), .i64);
        }
        return self.builder.emit(.{ .length = .{ .operand = obj } }, self.module.types.lenTypeOf(obj_ty));
    }

    /// The length of a container as an `i64` — a fat pointer's length word
    /// widened out of its declared `Len`, so the index/range machinery works in
    /// one integer width whatever the slice's ABI.
    pub fn emitLengthI64(self: *Lowering, obj: Ref, obj_ty: TypeId) Ref {
        const len = self.emitLength(obj, obj_ty);
        const len_ty = self.builder.getRefType(len);
        if (len_ty == .i64) return len;
        return self.builder.emit(.{ .widen = .{ .operand = len, .from = len_ty, .to = .i64 } }, .i64);
    }

    /// An integer position (a range or slice bound, a part index) as the `i64`
    /// its offset arithmetic runs in, extended by its own signedness. A
    /// payload-less enum is its backing integer.
    pub fn positionI64(self: *Lowering, pos: Ref) Ref {
        const ty = self.builder.getRefType(pos);
        if (self.enumBackingType(ty)) |backing| return self.positionI64(self.coerceExplicit(pos, ty, backing));
        if (ty == .i64 or self.module.types.integerLayout(ty) == null) return pos;
        return self.coerceExplicit(pos, ty, .i64);
    }

    /// The element type when `ty` is a POINTER TO AN ARRAY (`*[N]T` → T),
    /// else null. Indexing auto-derefs this shape (GEP the pointee array
    /// through the pointer value); kept OUT of `getElementType` so the
    /// slice/subslice paths don't half-accept a raw pointer base.
    pub fn ptrToArrayElem(self: *Lowering, ty: TypeId) ?TypeId {
        if (ty.isBuiltin()) return null;
        const info = self.module.types.get(ty);
        if (info != .pointer) return null;
        const pointee = info.pointer.pointee;
        if (pointee.isBuiltin()) return null;
        const pi = self.module.types.get(pointee);
        return if (pi == .array) pi.array.element else null;
    }

    /// The element type when `ty` is a pointer to a slice (`*[]T`).  This
    /// shape auto-dereferences for indexing and `.len` per specs.md.
    pub fn ptrToSliceElem(self: *Lowering, ty: TypeId) ?TypeId {
        if (ty.isBuiltin()) return null;
        const info = self.module.types.get(ty);
        if (info != .pointer) return null;
        const pointee = info.pointer.pointee;
        return if (self.module.types.sliceInfoOf(pointee)) |ps| ps.element else null;
    }

    pub fn provenDepth(self: *Lowering, name: []const u8) usize {
        if (self.narrowed.count() == 0) return 0;
        const scope = self.scope orelse return 0;
        const id = scope.bindingId(name) orelse return 0;
        const proofs = self.narrowed.get(id) orelse return 0;
        var depth: usize = 0;
        while (depth < proofs.len and self.proofReaches(proofs[depth])) : (depth += 1) {}
        return depth;
    }

    pub fn provenPresent(self: *Lowering, name: []const u8) bool {
        return self.provenDepth(name) > 0;
    }

    pub fn narrowedType(self: *Lowering, node: *const ast.Node, ty: TypeId) TypeId {
        if (node.data != .identifier) return ty;
        return self.narrowedNameType(node.data.identifier.name, ty);
    }

    /// The type the binding `name` of declared type `ty` reads as here: `ty`
    /// with each optional layer a guard proved present peeled.
    pub fn narrowedNameType(self: *Lowering, name: []const u8, ty: TypeId) TypeId {
        var depth = self.provenDepth(name);
        var cur = ty;
        while (depth > 0 and !cur.isBuiltin()) : (depth -= 1) {
            const info = self.module.types.get(cur);
            if (info != .optional) break;
            cur = info.optional.child;
        }
        return cur;
    }

    pub fn narrowedOptionalType(self: *Lowering, node: *const ast.Node, ty: TypeId) TypeId {
        if (node.data != .identifier) return ty;
        var depth = self.provenDepth(node.data.identifier.name);
        var cur = ty;
        while (depth > 0 and !cur.isBuiltin()) : (depth -= 1) {
            const info = self.module.types.get(cur);
            if (info != .optional) break;
            const child = info.optional.child;
            if (child.isBuiltin() or self.module.types.get(child) != .optional) break;
            cur = child;
        }
        return cur;
    }

    pub const NarrowedRef = struct { ref: Ref, ty: TypeId };

    pub fn unwrapNarrowedRef(self: *Lowering, ref: Ref, ty: TypeId) NarrowedRef {
        var depth = self.narrowed_refs.get(ref) orelse return .{ .ref = ref, .ty = ty };
        var cur_ref = ref;
        var cur_ty = ty;
        while (depth > 0 and !cur_ty.isBuiltin()) : (depth -= 1) {
            const info = self.module.types.get(cur_ty);
            if (info != .optional) break;
            cur_ty = info.optional.child;
            cur_ref = self.builder.optionalUnwrap(cur_ref, cur_ty);
        }
        return .{ .ref = cur_ref, .ty = cur_ty };
    }

    pub fn unwrapNarrowedOptionalRef(self: *Lowering, ref: Ref, ty: TypeId) NarrowedRef {
        var depth = self.narrowed_refs.get(ref) orelse return .{ .ref = ref, .ty = ty };
        var cur_ref = ref;
        var cur_ty = ty;
        while (depth > 0 and !cur_ty.isBuiltin()) : (depth -= 1) {
            const info = self.module.types.get(cur_ty);
            if (info != .optional) break;
            const child = info.optional.child;
            if (child.isBuiltin() or self.module.types.get(child) != .optional) break;
            cur_ty = child;
            cur_ref = self.builder.optionalUnwrap(cur_ref, cur_ty);
        }
        return .{ .ref = cur_ref, .ty = cur_ty };
    }

    pub fn narrowedPayloadAddress(self: *Lowering, slot: Ref, opt_ty: TypeId, depth: usize) struct { ptr: Ref, ty: TypeId } {
        var cur_ptr = slot;
        var cur_ty = opt_ty;
        var left = depth;
        while (left > 0 and !cur_ty.isBuiltin()) : (left -= 1) {
            const info = self.module.types.get(cur_ty);
            if (info != .optional) break;
            cur_ptr = self.optionalPayloadAddress(cur_ptr, cur_ty);
            cur_ty = info.optional.child;
        }
        return .{ .ptr = cur_ptr, .ty = cur_ty };
    }

    pub fn killNarrowing(self: *Lowering, name: []const u8) void {
        const scope = self.scope orelse return;
        const id = scope.bindingId(name) orelse return;
        _ = self.narrowed.remove(id);
    }

    /// The payload type a container use site (index, slice, generic binding)
    /// sees for `node`: a guard-narrowed optional local whose payload is
    /// indexable presents that payload — the guard proved presence, so `o[i]`
    /// and `o.method()` reach the container itself. `null` for every other
    /// shape, and the declared type stands: an un-narrowed `o[i]` keeps its
    /// optional-chain result.
    pub fn narrowedContainerChild(self: *Lowering, node: *const ast.Node) ?TypeId {
        if (node.data != .identifier) return null;
        if (!self.provenPresent(node.data.identifier.name)) return null;
        const ty = self.inferExprType(node);
        const child = self.narrowedType(node, ty);
        if (child == ty) return null;
        const elem = self.ptrToArrayElem(child) orelse self.ptrToSliceElem(child) orelse self.getElementType(child);
        return if (elem == .unresolved) null else child;
    }

    /// The payload VALUE of a guard-narrowed container local.
    pub fn lowerNarrowedContainer(self: *Lowering, node: *const ast.Node) Ref {
        const opt = self.lowerExpr(node);
        return self.unwrapNarrowedRef(opt, self.inferExprType(node)).ref;
    }

    /// The payload STORAGE of a guard-narrowed container local — the optional's
    /// slot reinterpreted as its payload, so an in-place element write reaches
    /// the local itself rather than an unwrapped copy.
    pub fn narrowedContainerPtr(self: *Lowering, node: *const ast.Node) Ref {
        const slot = self.getExprAlloca(node) orelse self.lowerExprAsPtr(node);
        const depth = if (node.data == .identifier) self.provenDepth(node.data.identifier.name) else 1;
        return self.narrowedPayloadAddress(slot, self.inferExprType(node), depth).ptr;
    }

    /// The address of the payload of the `opt_ty` optional stored at `slot`.
    /// Beside a presence flag the payload is the first member; every other
    /// optional's payload is the optional's own storage.
    pub fn optionalPayloadAddress(self: *Lowering, slot: Ref, opt_ty: TypeId) Ref {
        const child = self.module.types.get(opt_ty).optional.child;
        const ptr_ty = self.module.types.ptrTo(child);
        if (self.module.types.optionalShape(child) == .flag) return self.builder.structGepTyped(slot, 0, ptr_ty, opt_ty);
        return self.builder.emit(.{ .addr_of = .{ .operand = slot } }, ptr_ty);
    }

    /// The base an element GEP addresses through for container `node` of type
    /// `obj_ty` (already peeled to `narrowed_child` where one applies). An array
    /// addresses its storage IN PLACE — a loaded array VALUE is a copy and the
    /// write would be dropped; every other container carries its pointer in the
    /// value itself.
    pub fn indexBase(self: *Lowering, node: *const ast.Node, obj_ty: TypeId, narrowed_child: ?TypeId) Ref {
        if (!obj_ty.isBuiltin() and self.module.types.get(obj_ty) == .array) return self.containerStorage(node, narrowed_child);
        if (narrowed_child != null) return self.derefPtrToSliceIndexBase(self.lowerNarrowedContainer(node), obj_ty);
        return self.derefPtrToSliceIndexBase(self.lowerExpr(node), obj_ty);
    }

    /// The address of container `node`'s own storage.
    pub fn containerStorage(self: *Lowering, node: *const ast.Node, narrowed_child: ?TypeId) Ref {
        if (narrowed_child != null) return self.narrowedContainerPtr(node);
        return self.getExprAlloca(node) orelse self.lowerExprAsPtr(node);
    }

    /// Load the slice value behind a `*[]T` index base. Other indexable bases
    /// are already values in the representation expected by index_get/GEP.
    pub fn derefPtrToSliceIndexBase(self: *Lowering, base: Ref, ty: TypeId) Ref {
        if (self.ptrToSliceElem(ty) == null) return base;
        return self.builder.load(base, self.module.types.get(ty).pointer.pointee);
    }

    pub fn isFloat(ty: TypeId) bool {
        return ty == .f32 or ty == .f64;
    }

    fn underOptionals(self: *Lowering, target: ?TypeId) ?TypeId {
        var ty = target orelse return null;
        while (!ty.isBuiltin()) {
            const info = self.module.types.get(ty);
            if (info != .optional) return ty;
            ty = info.optional.child;
        }
        return ty;
    }

    pub fn floatContext(self: *Lowering, target: ?TypeId) ?TypeId {
        const ty = self.underOptionals(target) orelse return null;
        return if (isFloat(ty)) ty else null;
    }

    pub fn integerContext(self: *Lowering, target: ?TypeId) ?TypeId {
        const ty = self.underOptionals(target) orelse return null;
        return if (self.isIntEx(ty)) ty else null;
    }

    pub fn isAdaptableFloat(self: *Lowering, node: *const Node) bool {
        return program_index_mod.isAdaptableFloat(node, self);
    }

    pub fn untypedString(self: *Lowering, node: *const Node) ?ast.StringLiteral {
        return program_index_mod.untypedString(node, self);
    }

    pub const untypedLeaf = lower_comptime.untypedLeaf;

    pub fn floatLeafType(self: *Lowering, node: *const Node) ?TypeId {
        switch (node.data) {
            .identifier, .type_expr, .field_access => {},
            else => return null,
        }
        const ty = self.inferExprType(node);
        return if (isFloat(ty)) ty else null;
    }

    pub fn adoptFloatValue(self: *Lowering, value: f64, ty: TypeId, span: ast.Span) f64 {
        const adopted: f64 = if (ty == .f32) @as(f32, @floatCast(value)) else value;
        if (!std.math.isFinite(adopted)) {
            if (self.diagnostics) |d| d.addFmt(.err, span, "float constant overflows '{s}'", .{self.formatTypeName(ty)});
        }
        return adopted;
    }

    /// The type of `lhs op rhs` for an arithmetic, bitwise or shift `op`, or
    /// why its operands have none.
    pub const ArithResult = union(enum) {
        type: TypeId,
        /// Integers of opposite signedness that do not widen into each other.
        signedness,
        /// A scalar that does not convert implicitly to its vector peer's lane type.
        lane,
    };

    /// Two numeric scalars meet at their common type, a scalar meets a vector
    /// at the vector when it converts implicitly to the lane type, and a shift
    /// keeps its left operand's type.
    pub fn arithResultType(self: *Lowering, op: ast.BinaryOp.Op, lhs_ty: TypeId, rhs_ty: TypeId) ArithResult {
        if (op == .shl or op == .shr) return .{ .type = lhs_ty };
        const coercions = self.coercionResolver();
        const l_scalar = coercions.isNumericScalar(lhs_ty);
        const r_scalar = coercions.isNumericScalar(rhs_ty);
        if (l_scalar and r_scalar) return switch (coercions.numericMeet(lhs_ty, rhs_ty)) {
            .type => |ty| .{ .type = ty },
            .signedness => .signedness,
        };
        if (r_scalar and self.isVectorType(lhs_ty)) return self.vectorScalarMeet(lhs_ty, rhs_ty);
        if (l_scalar and self.isVectorType(rhs_ty)) return self.vectorScalarMeet(rhs_ty, lhs_ty);
        return .{ .type = lhs_ty };
    }

    fn vectorScalarMeet(self: *Lowering, vector_ty: TypeId, scalar_ty: TypeId) ArithResult {
        const lane = self.module.types.get(vector_ty).vector.element;
        const coercions = self.coercionResolver();
        if (!coercions.isNumericScalar(lane)) return .lane;
        return switch (coercions.numericMeet(scalar_ty, lane)) {
            .type => |ty| if (ty == lane) .{ .type = vector_ty } else .lane,
            .signedness => .lane,
        };
    }

    /// The type an untyped operand of an arithmetic or bitwise `op` takes from
    /// its typed peer.
    pub fn untypedOperandType(self: *Lowering, op: ast.BinaryOp.Op, operand: *const Node, peer: *const Node) ?TypeId {
        if (program_index_mod.untypedConst(peer, self) != null) return null;
        return self.untypedOperandTypeAt(op, operand, self.operandType(self.inferExprType(peer)));
    }

    /// `untypedOperandType` beside a peer whose operand type is `peer_ty`.
    pub fn untypedOperandTypeBeside(self: *Lowering, op: ast.BinaryOp.Op, operand: *const Node, peer: *const Node, peer_ty: TypeId) ?TypeId {
        if (program_index_mod.untypedConst(peer, self) != null) return null;
        return self.untypedOperandTypeAt(op, operand, peer_ty);
    }

    /// The type an untyped operand of an arithmetic or bitwise `op`, or of a
    /// comparison with a vector, takes from a peer of `peer_ty`: an integer
    /// takes a numeric peer's type or a vector peer's lane type, and a float
    /// takes a vector peer's float lane type.
    pub fn untypedOperandTypeAt(self: *Lowering, op: ast.BinaryOp.Op, operand: *const Node, peer_ty: TypeId) ?TypeId {
        switch (op) {
            .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor => {},
            .eq, .neq, .lt, .lte, .gt, .gte => if (!self.isVectorType(peer_ty)) return null,
            else => return null,
        }
        const kind = program_index_mod.untypedConst(operand, self) orelse return null;
        if (kind == .string) return null;
        const coercions = self.coercionResolver();
        if (self.isVectorType(peer_ty)) {
            const lane = self.module.types.get(peer_ty).vector.element;
            const adopts = if (kind == .integer) coercions.isNumericScalar(lane) else isFloat(lane);
            return if (adopts) lane else null;
        }
        return if (kind == .integer and coercions.isNumericScalar(peer_ty)) peer_ty else null;
    }

    pub fn isVectorType(self: *Lowering, ty: TypeId) bool {
        return !ty.isBuiltin() and self.module.types.get(ty) == .vector;
    }

    /// Carry-rule resolution outcome for a namespace alias, diagnostic-free.
    pub const AliasVerdict = union(enum) {
        /// No edge anywhere visible from the current file binds this alias.
        none,
        /// ≥2 DIRECT flat imports carry the alias to DISTINCT targets.
        ambiguous,
        /// The alias resolves — own edge, or carried over one flat hop.
        target: imports_mod.NamespaceTarget,
    };

    /// Resolve a namespace alias visible from the current source file under
    /// the carry rule: the file's OWN `ns :: @import` edge wins; otherwise an
    /// alias declared by a DIRECT flat import is carried (one level — flat
    /// edges of flat edges do not chain). Two distinct carried targets for
    /// the same alias are ambiguous.
    pub fn namespaceAliasVerdict(self: *Lowering, alias: []const u8) AliasVerdict {
        const from = self.current_source_file orelse return .none;
        return self.namespaceAliasVerdictFrom(alias, from);
    }

    /// `namespaceAliasVerdict` with an explicit querying source — for callers
    /// resolving an alias on behalf of ANOTHER module (e.g. following a const
    /// alias decl whose RHS is `ns.X`: `ns` binds in the alias author's file,
    /// not the use site's).
    pub fn namespaceAliasVerdictFrom(self: *Lowering, alias: []const u8, from: []const u8) AliasVerdict {
        if (self.localTypeDeclared(alias, from)) return .none;
        return self.namespaceAliasVerdictIn(alias, self.environmentForSource(from).?);
    }

    pub fn namespaceAliasVerdictIn(self: *Lowering, alias: []const u8, environment: imports_mod.EnvironmentId) AliasVerdict {
        const table = self.program_index.declarations();
        const own = table.environment(environment);
        if (own.namespaces.get(alias)) |t| return .{ .target = t };
        const direct = self.program_index.flatImports(environment) orelse return .none;
        var found: ?imports_mod.NamespaceTarget = null;
        var it = direct.keyIterator();
        while (it.next()) |dep| {
            const dep_scope = table.fileScope(dep.*) orelse continue;
            const t = dep_scope.namespaces.get(alias) orelse continue;
            // A private alias works only in its author file — it is never
            // carried over a flat hop.
            if (t.visibility == .private) continue;
            if (found) |f| {
                if (f.environment != t.environment) return .ambiguous;
            } else found = t;
        }
        return if (found) |f| .{ .target = f } else .none;
    }

    /// `namespaceAliasVerdict` with the ambiguity diagnosed in place; callers
    /// that don't distinguish ambiguous-from-missing use this form.
    pub fn namespaceAliasTarget(self: *Lowering, alias: []const u8, span: ?ast.Span) ?imports_mod.NamespaceTarget {
        switch (self.namespaceAliasVerdict(alias)) {
            .target => |t| return t,
            .ambiguous => {
                if (self.diagnostics) |d| {
                    d.addFmt(.err, span, "namespace '{s}' is ambiguous: aliases from multiple flat-imported modules point at different targets; declare the alias locally", .{alias});
                }
                return null;
            },
            .none => return null,
        }
    }

    /// Source-aware UFCS alias lookup: a `private` alias rewrites calls only
    /// in its declaring file; a public alias keeps its program-wide dispatch.
    pub fn ufcsAliasTarget(self: *Lowering, name: []const u8) ?[]const u8 {
        const alias = self.program_index.lookup(.ufcs_alias, name) orelse return null;
        if (alias.private_source) |authority| {
            const requester = self.current_source_file orelse self.main_file orelse authority;
            if (!std.mem.eql(u8, requester, authority)) return null;
        }
        return alias.target;
    }

    /// True when ANY module in the program declares `alias` as a namespace
    /// edge — distinguishes a not-visible alias (gate error) from a name that
    /// was never an alias at all (fall through to other resolution).
    pub fn aliasDeclaredAnywhere(self: *Lowering, alias: []const u8) bool {
        const table = self.program_index.decl_table orelse return false;
        for (table.environments.items) |env| {
            if (env.namespaces.contains(alias)) return true;
        }
        return false;
    }

    /// The selected namespace member's function, following authored aliases.
    pub fn namespaceFnMember(self: *Lowering, target: *const imports_mod.NamespaceTarget, name: []const u8) ?*const ast.FnDecl {
        for (target.member_ids) |id| {
            const decl = self.program_index.declaration(id).node.?;
            // A private member exists only for its declaring file. The
            // full-path verdict has already vetted selected members (and may
            // have legitimately pinned `current_source_file` to the target);
            // this guards the direct one-hop probes.
            if (decl.visibility == .private) {
                const authority = decl.source_file orelse target.target_module_path;
                const requester = self.current_source_file orelse self.main_file orelse authority;
                if (!std.mem.eql(u8, requester, authority)) continue;
            }
            switch (decl.data) {
                .fn_decl => |*fd| if (std.mem.eql(u8, fd.name, name)) return fd,
                .const_decl => |*cd| if (std.mem.eql(u8, cd.name, name)) {
                    if (cd.value.data == .fn_decl) return &cd.value.data.fn_decl;
                    // A namespace function re-export (`write :: c.write`) is
                    // still a member of THIS namespace. Follow the alias from
                    // the declaration's own source so calls through the outer
                    // namespace inherit the terminal function's signature and
                    // dispatch, instead of falling through to an unrelated
                    // same-named global winner.
                    const from = decl.source_file orelse target.target_module_path;
                    if (self.aliasedFnDecl(cd, from)) |fd| return fd;
                },
                else => {},
            }
        }
        return null;
    }

    pub const QualifiedMember = struct {
        author: resolver_mod.RawAuthor,
        member: []const u8,
    };

    pub const AmbiguousQualified = struct {
        name: []const u8,
        scope_member: bool,

        pub fn diagnose(self: AmbiguousQualified, diagnostics: *errors.DiagnosticList, span: ?ast.Span) void {
            if (self.scope_member) {
                diagnostics.addFmt(.err, span, "scope member '{s}' is ambiguous: it is declared in multiple reachable files", .{self.name});
            } else {
                diagnostics.addFmt(.err, span, "namespace '{s}' is ambiguous: aliases from multiple flat-imported modules point at different targets; declare the alias locally", .{self.name});
            }
        }
    };

    pub const MissingMember = struct {
        namespace: []const u8,
        member: []const u8,
        environment: ?imports_mod.EnvironmentId,
        scope_view: ?resolver_mod.ScopeView = null,
    };

    /// Scope headers retain the querying view; aliases resolve in their author context.
    pub const QualifiedMemberVerdict = union(enum) {
        /// The root is not a namespace alias from `from`, or an intermediate
        /// segment is an ordinary authored value/type member. The caller may
        /// continue with its non-namespace field/type interpretation.
        not_qualified,
        /// An already-proved namespace lacks the next alias/member.
        missing: MissingMember,
        /// A namespace alias with distinct imported targets, or a scope member
        /// declared in multiple reachable files.
        ambiguous: AmbiguousQualified,
        selected: QualifiedMember,
    };

    /// Whether `name` currently denotes a VALUE in the caller's resolution
    /// domain.  This is deliberately source-aware: the process-wide value
    /// maps are only registration indexes and a namespaced-only/global value
    /// must not shadow a namespace alias in an unrelated source.
    ///
    /// Lexical and active specialization bindings win first.  A registered
    /// module global/const counts only when the source-aware author selector
    /// says it is visible from the current source; `.not_visible` therefore
    /// leaves a same-spelled namespace alias available.
    pub fn identifierBindsVisibleValue(self: *Lowering, name: []const u8) bool {
        if (self.scope) |scope| {
            if (scope.lookup(name) != null) return true;
        }
        if (self.comptime_param_nodes) |m| if (m.contains(name)) return true;
        if (self.comptime_value_bindings) |m| if (m.contains(name)) return true;
        if (self.comptime_value_ref_bindings) |m| if (m.contains(name)) return true;
        if (self.pack_arg_nodes) |m| if (m.contains(name)) return true;
        if (self.pack_param_count) |m| if (m.contains(name)) return true;
        if (self.pack_arg_types) |m| if (m.contains(name)) return true;
        if (self.rangeCursorValue(name) != null) return true;
        if (self.comptime_constants.contains(name)) return true;

        if (self.lookupGlobal(name) != null) {
            switch (self.selectGlobalAuthor(name)) {
                .resolved, .untracked => return true,
                .not_a_global, .ambiguous, .not_visible => {},
            }
        }
        if (self.program_index.lookup(.module_const, name) != null) {
            switch (self.selectModuleConst(name)) {
                .resolved, .own_opaque => return true,
                .not_a_const, .ambiguous, .none => {},
            }
        }
        return false;
    }

    pub fn qualifiedMemberVerdictFrom(self: *Lowering, path: []const u8, from: []const u8) QualifiedMemberVerdict {
        const first_dot = std.mem.indexOfScalar(u8, path, '.') orelse return .not_qualified;
        if (self.localTypeDeclared(path[0..first_dot], from)) return .not_qualified;
        const table = self.program_index.declarations();
        var resolver_ = self.resolver();
        const context = self.lookupContext(self.environmentForSource(from).?);
        var selected = switch (resolver_.selectPath(path[0..first_dot], context)) {
            .selected => |value| value,
            .ambiguous => {
                const authors = resolver_.collectInContext(path[0..first_dot], context);
                defer self.alloc.free(authors.flat);
                for (authors.flat) |author| {
                    if (resolver_.qualifier(.{ .declaration = author.id, .view = context }) != null)
                        return .{ .ambiguous = .{ .name = path[0..first_dot], .scope_member = false } };
                }
                return .not_qualified;
            },
            .missing => return .not_qualified,
        };
        // A path is selected as its context's source asks, so a prefix of `path`
        // selects what its last member does only when `from` is that source.
        const from_context = std.mem.eql(u8, from, context.source());
        var qualifier_start: usize = 0;
        var start = first_dot + 1;
        while (true) {
            const qualifier = resolver_.qualifier(selected) orelse return .not_qualified;
            const end = if (std.mem.indexOfScalarPos(u8, path, start, '.')) |dot| dot else path.len;
            const name = path[start..end];
            const member = if (from_context) resolver_.selectPath(path[0..end], context) else resolver_.selectMember(qualifier, name, from);
            if (build_options.verify_lookup_memo and from_context) std.debug.assert(std.meta.eql(member, resolver_.selectMember(qualifier, name, from)));
            selected = switch (member) {
                .selected => |value| value,
                .ambiguous => return .{ .ambiguous = .{ .name = path[0..end], .scope_member = qualifier == .scope } },
                .missing => return .{ .missing = .{
                    .namespace = path[qualifier_start .. start - 1],
                    .member = name,
                    .scope_view = if (qualifier == .scope) qualifier.scope else null,
                    .environment = switch (qualifier) {
                        .namespace => |namespace| namespace.environment,
                        .scope => |scope| table.findEnvironment(scope.context.root().environment, scope.path),
                    },
                } },
            };
            if (end == path.len) {
                const info = table.get(selected.declaration);
                const author = table.author(selected.declaration, info.source.?) orelse return .not_qualified;
                return .{ .selected = .{ .author = author, .member = name } };
            }
            qualifier_start = start;
            start = end + 1;
        }
    }

    pub fn isScopeDesignator(self: *Lowering, node: *const Node) bool {
        const environment = self.current_environment orelse return false;
        const path = imports_mod.aliasPath(self.alloc, node) orelse return false;
        defer self.alloc.free(path);
        const head = path[0 .. std.mem.indexOfScalar(u8, path, '.') orelse path.len];
        if (self.identifierBindsVisibleValue(head)) return false;
        var resolver_ = self.resolver();
        const selection = resolver_.selectPath(path, self.lookupContext(environment));
        if (selection != .selected) return false;
        const qualifier = resolver_.qualifier(selection.selected) orelse return false;
        return qualifier == .scope;
    }

    /// The declaration a callee (`f`, `ns.f`, `s.t.f`) selects in the current
    /// lexical context.
    pub fn calleeDeclaration(self: *Lowering, callee: *const Node) ?imports_mod.DeclId {
        const environment = self.current_environment orelse return null;
        const path = imports_mod.aliasPath(self.alloc, callee) orelse return null;
        defer self.alloc.free(path);
        var resolver_ = self.resolver();
        const selection = resolver_.selectPath(path, self.lookupContext(environment));
        return if (selection == .selected) selection.selected.declaration else null;
    }

    /// The function a callee selects in the current lexical context.
    pub fn calleeFunction(self: *Lowering, callee: *const Node) ?*const ast.FnDecl {
        const id = self.calleeDeclaration(callee) orelse return null;
        return lower_decl.fnDeclOfRaw(self.program_index.declaration(id).ref orelse return null);
    }

    pub fn selectedFunction(self: *Lowering, member: QualifiedMember) ?*const ast.FnDecl {
        const selected = self.callableAuthorFn(member.author) orelse return null;
        return selected.decl;
    }

    /// A name-lookup MISS is the one non-monotone half of the declaration
    /// namespace: a hit can never be taken back, but a miss is repaired by any
    /// branch that has not been selected yet. Under the discipline the miss
    /// waits until the exact scope it would have to come from is final (§7.9);
    /// at finality the ordinary namespace diagnostic stands.
    pub fn namespaceMissWaits(self: *Lowering, miss: MissingMember) bool {
        if (!self.expansion.scheduled() or !self.namespaceMissPending(miss)) return false;
        self.awaitFact(std.fmt.allocPrint(self.alloc, "'{s}' to declare '{s}'", .{
            miss.namespace, miss.member,
        }) catch "a module scope to be final");
        return true;
    }

    /// The bare-name counterpart of `namespaceMissWaits`.
    pub fn bareNameMissWaits(self: *Lowering, name: []const u8) bool {
        if (!self.expansion.scheduled()) return false;
        const awaited = self.pendingLookup(null, name) orelse return false;
        self.awaitFact(std.fmt.allocPrint(self.alloc, "'{s}' to be declared", .{awaited}) catch @panic("out of memory"));
        return true;
    }

    /// Record a fact the current fold waits on. Everything the fold lowers from
    /// its first wait on is lowered again once the fact fires, so what it
    /// reports meanwhile is dropped when the fold ends.
    pub fn awaitFact(self: *Lowering, fact: []const u8) void {
        if (self.expansion.awaited == null) self.speculation = self.reportMark();
        self.expansion.awaitFact(fact);
    }

    /// A monomorph whose body ended. One lowered while the fold awaits leaves
    /// its cache, and its slot returns to an extern stub under its name,
    /// keeping its signature, which the next instantiation upgrades in place.
    /// One a fold attempt finished before its first wait is kept for the
    /// attempt's end.
    pub fn instanceEnded(self: *Lowering, cache: *instances.Cache(FuncId), key: instances.Key, fid: FuncId) void {
        if (self.expansion.awaiting()) return self.discardInstance(cache, key, fid);
        if (self.expansion.folding) self.fold_bodies.append(self.alloc, .{ .instance = .{
            .func = fid,
            .cache = cache,
            .key = instances.ownKey(self.alloc, key),
        } }) catch @panic("out of memory");
    }

    fn discardInstance(self: *Lowering, cache: *instances.Cache(FuncId), key: instances.Key, fid: FuncId) void {
        self.module.discardToStub(fid);
        _ = cache.remove(key);
        _ = self.instance_names.remove(self.module.types.getString(self.module.getFunction(fid).name));
        _ = self.poisons_before_error.remove(fid);
    }

    /// A declared function or method whose body ended in the slot `fid`, which
    /// was `stub` before. One that ended while the fold awaits takes back its
    /// stub; one a fold attempt finished before its first wait is kept for the
    /// attempt's end.
    pub fn declaredBodyEnded(self: *Lowering, fid: FuncId, stub: Function, name: []const u8) void {
        if (self.expansion.awaiting()) return self.restoreDeclared(fid, stub, name);
        if (self.expansion.folding) self.fold_bodies.append(self.alloc, .{ .declared = .{
            .func = fid,
            .stub = stub,
            .name = name,
        } }) catch @panic("out of memory");
    }

    fn restoreDeclared(self: *Lowering, fid: FuncId, stub: Function, name: []const u8) void {
        self.module.restoreStub(fid, stub);
        _ = self.lowered_fids.remove(fid);
        _ = self.lowered_functions.remove(name);
        _ = self.poisons_before_error.remove(fid);
    }

    /// A function lowered under `name` with no declared slot whose body ended.
    /// One that ended while the fold awaits returns to an extern stub under
    /// that name; one a fold attempt finished before its first wait is kept
    /// for the attempt's end.
    pub fn localBodyEnded(self: *Lowering, fid: FuncId, name: []const u8) void {
        if (self.expansion.awaiting()) return self.restoreLocal(fid, name);
        if (self.expansion.folding) self.fold_bodies.append(self.alloc, .{ .local = .{
            .func = fid,
            .name = name,
        } }) catch @panic("out of memory");
    }

    fn restoreLocal(self: *Lowering, fid: FuncId, name: []const u8) void {
        self.module.discardToStub(fid);
        _ = self.lowered_functions.remove(name);
        _ = self.poisons_before_error.remove(fid);
    }

    /// A lambda whose body ended, the literal `key` names. A fold attempt that
    /// ends awaiting returns to its stub, and lowers again, one that ended
    /// while it awaited, or one it finished before its first wait that the
    /// attempt's end returns.
    pub fn lambdaEnded(self: *Lowering, fid: FuncId, key: LambdaKey) void {
        if (self.expansion.awaiting()) {
            self.awaited_bodies.append(self.alloc, fid) catch @panic("out of memory");
            _ = self.poisons_before_error.remove(fid);
        } else if (self.expansion.folding) self.fold_bodies.append(self.alloc, .{ .lambda = .{ .func = fid, .key = key } }) catch @panic("out of memory");
    }

    /// A compile-time evaluation's wrapper whose body ended. A fold attempt
    /// that ends awaiting returns to its stub one that ended while it awaited,
    /// or one it finished before its first wait that the attempt's end
    /// returns, and the fold lowers its reader again.
    pub fn wrapperEnded(self: *Lowering, fid: FuncId) void {
        if (self.expansion.awaiting()) {
            self.awaited_bodies.append(self.alloc, fid) catch @panic("out of memory");
            _ = self.poisons_before_error.remove(fid);
        } else if (self.expansion.folding) self.fold_bodies.append(self.alloc, .{ .wrapper = fid }) catch @panic("out of memory");
    }

    /// A `@run` module constant registered as `global`, run by `wrapper`. One a
    /// fold attempt registers is kept for the attempt's end.
    pub fn constantRegistered(self: *Lowering, declaration: imports_mod.DeclId, global: inst_mod.GlobalId, wrapper: FuncId) void {
        if (self.expansion.folding) self.fold_bodies.append(self.alloc, .{ .constant = .{
            .declaration = declaration,
            .global = global,
            .wrapper = wrapper,
        } }) catch @panic("out of memory");
    }

    /// Report a refusal of a return nothing typed, about the body being built.
    /// One a fold attempt reports before its first wait is taken back with
    /// that body, when the attempt's end returns it to its stub.
    pub fn refuseNothingTyped(self: *Lowering, d: *errors.DiagnosticList, span: ast.Span, comptime fmt: []const u8, args: anytype) void {
        const before = d.items.items.len;
        const id = d.addFmtId(.err, span, fmt, args);
        if (id != before or !self.expansion.folding or self.expansion.awaiting()) return;
        const func = self.builder.cursor.func orelse return;
        self.fold_refusals.append(self.alloc, .{ .diagnostic = id, .func = func }) catch @panic("out of memory");
    }

    /// Whether an error stands for a `poison` emitted now to follow: one
    /// reported, other than a refusal a fold attempt may take back.
    fn errorStands(self: *Lowering, d: *const errors.DiagnosticList) bool {
        if (self.fold_refusals.items.len == 0) return d.hasErrors();
        return d.errorCount() > self.fold_refusals.items.len;
    }

    /// The value of a site that reported an error. Under muted diagnostics
    /// the pass suppressed that error, so it is counted here.
    pub fn poison(self: *Lowering, ty: TypeId) Ref {
        if (self.builder.cursor.dead) return .dead;
        self.countPoison();
        return self.builder.poison(ty);
    }

    /// Account for a `poison` about to be appended: the error a muted pass
    /// suppressed, or, outside a wait and with no error standing, one against
    /// the body that holds it.
    fn countPoison(self: *Lowering) void {
        const d = self.diagnostics orelse {
            self.muted_errors += 1;
            return;
        };
        if (self.expansion.awaiting() or self.errorStands(d)) return;
        const entry = self.poisons_before_error.getOrPut(self.alloc, self.builder.cursor.func.?) catch @panic("out of memory");
        if (entry.found_existing) {
            entry.value_ptr.count += 1;
        } else entry.value_ptr.* = .{ .count = 1, .span = self.builder.currentSpan(), .source_file = self.current_source_file };
    }

    /// The value of a site the current fold awaits.
    pub fn awaiting(self: *Lowering, ty: TypeId) Ref {
        std.debug.assert(self.expansion.awaiting());
        return self.builder.awaiting(ty);
    }

    /// The value of a site with no type to give it: `awaiting` while the
    /// fold awaits, a `poison` otherwise.
    pub fn typelessRecovery(self: *Lowering) Ref {
        return if (self.expansion.awaiting()) self.awaiting(.unresolved) else self.poison(.unresolved);
    }

    /// The recovery or wait value `recovery` is, at `ty`: `recovery` itself
    /// when it already has that type.
    pub fn recoveryAt(self: *Lowering, recovery: Ref, ty: TypeId) Ref {
        if (self.builder.getRefType(recovery) == ty) return recovery;
        return if (self.builder.getRefOp(recovery).? == .awaiting) self.awaiting(ty) else self.poison(ty);
    }

    /// The recovery or wait value a bare name is bound to, when it is one.
    pub fn recoveryBinding(self: *Lowering, node: *const Node) ?Ref {
        if (node.data != .identifier) return null;
        const scope = self.scope orelse return null;
        const sb = scope.lookupBoundary(node.data.identifier.name);
        if (sb.crossed != .none) return null;
        const binding = sb.binding orelse return null;
        if (binding.is_alloca or !self.isRecovery(binding.ref)) return null;
        return binding.ref;
    }

    /// Whether `ref` is a recovery or wait value.
    pub fn isRecovery(self: *Lowering, ref: Ref) bool {
        const op = self.builder.getRefOp(ref) orelse return false;
        return op == .poison or op == .awaiting;
    }

    /// Whether `ref` is a recovery or wait value with no type, so a check of
    /// its type has nothing to test.
    pub fn isTypelessRecovery(self: *Lowering, ref: Ref) bool {
        return self.isRecovery(ref) and self.builder.getRefType(ref) == .unresolved;
    }

    /// The op `Builder.append` makes of an instruction typed `.unresolved`:
    /// `awaiting` while the fold awaits, a `poison` otherwise.
    fn recoveryOp(ctx: *anyopaque) Builder.RecoveryOp {
        const self: *Lowering = @ptrCast(@alignCast(ctx));
        if (self.expansion.awaiting()) return .awaiting;
        self.countPoison();
        return .poison;
    }

    /// The recovery values the lowering's state lets a function hold: a
    /// `poison` once an error has been reported or a muted pass counted one,
    /// an `awaiting` while the fold awaits.
    pub fn allowedRecovery(self: *const Lowering) verify.Allowed {
        const reported = if (self.diagnostics orelse self.muted_diagnostics) |d| d.hasErrors() else false;
        return .{ .poison = reported or self.muted_errors > 0, .awaiting = self.expansion.awaiting() };
    }

    /// The recovery values `func` may hold where its body ends: those
    /// `allowedRecovery` allows, and a `poison` counted against the body,
    /// pending the error that explains it.
    fn allowedAtEnd(ctx: *anyopaque, func: FuncId) verify.Allowed {
        const self: *Lowering = @ptrCast(@alignCast(ctx));
        const allowed = self.allowedRecovery();
        return .{ .poison = allowed.poison or self.poisons_before_error.contains(func), .awaiting = allowed.awaiting };
    }

    pub fn installRecovery(self: *Lowering) void {
        self.builder.recovery = .{ .ctx = self, .op = recoveryOp, .allowed = allowedAtEnd };
    }

    /// Where the records of a fold attempt beginning now start.
    pub fn foldMark(self: *const Lowering) FoldMark {
        return .{ .bodies = self.fold_bodies.items.len, .refusals = self.fold_refusals.items.len, .dispatches = self.fold_dispatches.items.len };
    }

    /// End the fold attempt whose records start at `mark`; `outer` holds when
    /// it runs inside another attempt, which keeps what this one finished.
    ///
    /// An attempt that ends awaiting drops what it reported from its first
    /// wait on. It returns to their stubs the lambdas and wrappers whose body
    /// ended while it awaited, and drops the memo entries and formation
    /// instances of those lambdas. Of the bodies and `@run` constants it
    /// finished before that wait, it returns to their stubs those that hold a
    /// `poison` no error explains, and with them every one that names a body
    /// or constant returned, until no more join. Its next attempt lowers each
    /// again where it reaches it, and a refusal of a return nothing typed about
    /// one leaves with it.
    pub fn endFoldAttempt(self: *Lowering, mark: FoldMark, outer: bool) void {
        defer self.awaited_bodies.clearRetainingCapacity();
        defer if (!outer or self.expansion.awaiting()) {
            self.fold_bodies.shrinkRetainingCapacity(mark.bodies);
            self.fold_refusals.shrinkRetainingCapacity(mark.refusals);
            self.fold_dispatches.shrinkRetainingCapacity(mark.dispatches);
        };
        if (!self.expansion.awaiting()) return;
        self.dropReportsSince(self.speculation);
        for (self.awaited_bodies.items) |fid| self.module.discardToStub(fid);
        self.dropLambdaEntries(self.awaited_bodies.items);

        var set = ReturnSet.init(self, self.fold_bodies.items[mark.bodies..], self.fold_dispatches.items[mark.dispatches..]);
        defer set.deinit(self.alloc);
        if (!set.any) return;
        var joined = true;
        while (joined) {
            joined = false;
            for (set.bodies, set.returned) |body, *r| {
                if (r.* or !set.names(self, body.func())) continue;
                r.* = true;
                joined = true;
            }
        }
        var lambdas = std.ArrayList(FuncId).empty;
        defer lambdas.deinit(self.alloc);
        for (set.bodies, set.returned) |body, r| {
            if (!r) continue;
            switch (body) {
                .declared => |b| self.restoreDeclared(b.func, b.stub, b.name),
                .local => |b| self.restoreLocal(b.func, b.name),
                .instance => |b| self.discardInstance(b.cache, b.key, b.func),
                .lambda => |b| {
                    self.module.discardToStub(b.func);
                    _ = self.poisons_before_error.remove(b.func);
                    lambdas.append(self.alloc, b.func) catch @panic("out of memory");
                    self.returned_lambdas.put(self.alloc, b.key, b.func) catch @panic("out of memory");
                },
                .wrapper => |fid| {
                    self.module.discardToStub(fid);
                    _ = self.poisons_before_error.remove(fid);
                },
                .thunk => |b| {
                    self.module.discardToStub(b.func);
                    _ = self.poisons_before_error.remove(b.func);
                    b.vtable.slots[b.slot] = null;
                },
                .constant => |b| {
                    self.program_index.dropFact(.global, b.declaration);
                    self.module.globals.items[b.global.index()].comptime_func = null;
                },
            }
        }
        self.dropLambdaEntries(lambdas.items);

        const refusals = self.fold_refusals.items[mark.refusals..];
        var withdrawn = std.ArrayList(usize).empty;
        defer withdrawn.deinit(self.alloc);
        for (refusals) |refusal| if (set.by_func.get(refusal.func)) |i| if (set.returned[i]) {
            withdrawn.append(self.alloc, refusal.diagnostic) catch @panic("out of memory");
        };
        std.mem.sort(usize, withdrawn.items, {}, std.sort.desc(usize));
        if (self.diagnostics) |d| for (withdrawn.items) |id| d.withdraw(id);
    }

    /// The bodies a fold attempt finished before its first wait, and which of
    /// them return to their stubs.
    const ReturnSet = struct {
        bodies: []const FoldBody,
        dispatches: []const FoldDispatch,
        returned: []bool,
        by_func: std.AutoHashMapUnmanaged(FuncId, usize) = .empty,
        by_global: std.AutoHashMapUnmanaged(inst_mod.GlobalId, usize) = .empty,
        any: bool = false,

        /// Each body that holds a `poison` no error explains returns.
        fn init(l: *Lowering, bodies: []const FoldBody, dispatches: []const FoldDispatch) ReturnSet {
            var set = ReturnSet{ .bodies = bodies, .dispatches = dispatches, .returned = l.alloc.alloc(bool, bodies.len) catch @panic("out of memory") };
            for (bodies, set.returned, 0..) |body, *r, i| {
                r.* = l.poisons_before_error.contains(body.func());
                set.any = set.any or r.*;
                set.by_func.put(l.alloc, body.func(), i) catch @panic("out of memory");
                if (body == .constant) set.by_global.put(l.alloc, body.constant.global, i) catch @panic("out of memory");
            }
            return set;
        }

        fn deinit(set: *ReturnSet, alloc: Allocator) void {
            alloc.free(set.returned);
            set.by_func.deinit(alloc);
            set.by_global.deinit(alloc);
        }

        /// Whether the function `fid` names a returned body or constant: by a
        /// call, a closure, a function reference, a call through a protocol
        /// slot whose thunk is such a body, or a read of a global that is such
        /// a constant or whose initializer names such a body.
        fn names(set: *const ReturnSet, l: *Lowering, fid: FuncId) bool {
            for (l.module.getFunction(fid).blocks.items) |block| for (block.insts.items) |i| switch (i.op) {
                .call => |c| if (set.reaches(l, c.callee)) return true,
                .closure_create => |c| if (set.reaches(l, c.func)) return true,
                .func_ref => |f| if (set.reaches(l, f)) return true,
                .global_get, .global_addr => |g| if (set.globalNames(l, g)) return true,
                else => {},
            };
            for (set.dispatches) |d| {
                if (d.func == fid and set.slotReturned(d)) return true;
            }
            return false;
        }

        fn slotReturned(set: *const ReturnSet, d: FoldDispatch) bool {
            for (set.bodies, set.returned) |body, r| {
                if (!r or body != .thunk) continue;
                if (body.thunk.vtable.dispatch == d.dispatch and body.thunk.slot == d.slot) return true;
            }
            return false;
        }

        /// Whether calling or referring to `fid` reaches a returned body: it
        /// is one, or it is a function no fold attempt recorded — a thunk, a
        /// trampoline — that calls one.
        fn reaches(set: *const ReturnSet, l: *Lowering, fid: FuncId) bool {
            if (set.by_func.get(fid)) |i| return set.returned[i];
            for (l.module.getFunction(fid).blocks.items) |block| for (block.insts.items) |i| {
                const named: FuncId = switch (i.op) {
                    .call => |c| c.callee,
                    .closure_create => |c| c.func,
                    .func_ref => |f| f,
                    else => continue,
                };
                if (set.by_func.get(named)) |at| if (set.returned[at]) return true;
            };
            return false;
        }

        fn globalNames(set: *const ReturnSet, l: *Lowering, g: inst_mod.GlobalId) bool {
            if (set.by_global.get(g)) |i| if (set.returned[i]) return true;
            const init_val = l.module.globals.items[g.index()].init_val orelse return false;
            return set.constantNames(l, init_val);
        }

        fn constantNames(set: *const ReturnSet, l: *Lowering, value: inst_mod.ConstantValue) bool {
            return switch (value) {
                .func_ref => |f| set.reaches(l, f),
                .vtable => |ids| for (ids) |slot| {
                    const f = slot orelse continue;
                    if (set.reaches(l, f)) break true;
                } else false,
                .aggregate => |elems| for (elems) |e| {
                    if (set.constantNames(l, e)) break true;
                } else false,
                .int, .float, .boolean, .string, .null_val, .undef, .zeroinit, .global_ref => false,
            };
        }
    };

    /// Drop the memo entries and formation instances that name one of `fids`,
    /// so a later literal or call lowers the lambda again.
    fn dropLambdaEntries(self: *Lowering, fids: []const FuncId) void {
        if (fids.len == 0) return;
        var stale = std.ArrayList(TypeId).empty;
        defer stale.deinit(self.alloc);
        var it = self.unique_lambdas.iterator();
        while (it.next()) |entry| switch (entry.value_ptr.func) {
            .lowered => |fid| if (std.mem.indexOfScalar(FuncId, fids, fid) != null) {
                stale.append(self.alloc, entry.key_ptr.*) catch @panic("out of memory");
            },
            .formation => |formation| {
                var kept: usize = 0;
                for (formation.instances.items) |instance| {
                    if (std.mem.indexOfScalar(FuncId, fids, instance.func.lowered) != null) continue;
                    formation.instances.items[kept] = instance;
                    kept += 1;
                }
                formation.instances.shrinkRetainingCapacity(kept);
            },
        };
        for (stale.items) |ty| _ = self.unique_lambdas.remove(ty);
    }

    /// Fail at the first `poison` a function holds that no reported error
    /// explains: lowering ended with none reported, so none may stand.
    pub fn assertNoPoisonBeforeError(self: *const Lowering, d: *errors.DiagnosticList) void {
        var it = self.poisons_before_error.iterator();
        const entry = it.next() orelse return;
        const site = entry.value_ptr.*;
        const at = d.locate(site.source_file, site.span.start);
        std.debug.panic("{d} poison(s) in '{s}', the first at {s}:{d}:{d}, follow no reported error", .{
            site.count,
            self.module.types.getString(self.module.getFunction(entry.key_ptr.*).name),
            at.file,
            at.line,
            at.col,
        });
    }

    pub fn namespaceMissPending(self: *Lowering, miss: MissingMember) bool {
        const target: resolver_mod.Resolver.Qualifier = if (miss.scope_view) |view|
            .{ .scope = view }
        else
            .{ .namespace = .{ .table = self.program_index.declarations(), .environment = miss.environment orelse return false } };
        return self.pendingLookup(target, miss.member) != null;
    }

    /// The name a lookup of `name` waits on: `name` itself where only an
    /// undecided group can declare it, or what the held declaration it selects
    /// waits on.
    pub fn pendingLookup(self: *Lowering, target: ?resolver_mod.Resolver.Qualifier, name: []const u8) ?[]const u8 {
        const lookup = @import("../name_lookup.zig");
        const table = self.program_index.declarations();
        var resolver_ = self.resolver();
        var query = lookup.Query(*resolver_mod.Resolver).init(&resolver_, self.alloc);
        defer query.deinit();
        const context = self.lookupContext(self.current_environment orelse if (target) |qualifier| switch (qualifier) {
            .namespace => |namespace| namespace.environment,
            .scope => |scope| scope.context.environment,
        } else return null);
        const published = if (target) |qualifier|
            query.surface(qualifier, name, context.source()) catch @panic("out of memory")
        else
            query.bare(context, name, context.source()) catch @panic("out of memory");
        defer self.alloc.free(published.imported);
        if (published.found()) return self.held_decls.get((published.own orelse published.imported[0]).declaration.id);
        const contributions = self.expansion.contributions(table);
        defer self.alloc.free(contributions.declarations);
        defer self.alloc.free(contributions.spreads);
        defer self.alloc.free(contributions.imports);
        query.contributions = contributions;
        const possible = if (target) |qualifier|
            query.surface(qualifier, name, context.source()) catch @panic("out of memory")
        else
            query.bare(context, name, context.source()) catch @panic("out of memory");
        defer self.alloc.free(possible.imported);
        return if (possible.found()) name else null;
    }

    /// The unselected branch `name` would have read, and the declaration it
    /// would have read there. Null when anything published answers the name.
    pub fn untakenDeclaration(self: *Lowering, name: []const u8, read: NameRead) ?struct { branch: lower_worklist.Untaken, declaration: imports_mod.DeclId } {
        const lookup = @import("../name_lookup.zig");
        const table = self.program_index.declarations();
        var resolver_ = self.resolver();
        var query = lookup.Query(*resolver_mod.Resolver).init(&resolver_, self.alloc);
        defer query.deinit();
        const context = self.lookupContext(self.current_environment orelse return null);
        const published = query.bare(context, name, context.source()) catch @panic("out of memory");
        defer self.alloc.free(published.imported);
        if (published.found()) return null;
        for (self.expansion.untaken.items) |branch| {
            const contributions = self.expansion.untakenContributions(branch, table, self.program_index.module_cache);
            defer self.alloc.free(contributions.declarations);
            defer self.alloc.free(contributions.spreads);
            defer self.alloc.free(contributions.imports);
            query.contributions = contributions;
            const possible = query.bare(context, name, context.source()) catch @panic("out of memory");
            defer self.alloc.free(possible.imported);
            const selected = possible.own orelse if (possible.imported.len > 0) possible.imported[0] else continue;
            if (read == .dot_call and !dotCallable(self.program_index.declaration(selected.declaration.id))) continue;
            return .{ .branch = branch, .declaration = selected.declaration.id };
        }
        return null;
    }

    /// Report a `name` that only an unselected branch declares, as that
    /// branch. True when it is one.
    fn diagnoseUntakenBranch(self: *Lowering, name: []const u8, span: ?ast.Span, read: NameRead) bool {
        const d = self.diagnostics orelse return false;
        const untaken = self.untakenDeclaration(name, read) orelse return false;
        const id = d.addFmtId(.err, span, "'{s}' is declared only in a branch that is not taken", .{name});
        const saved = d.current_source_file;
        defer d.current_source_file = saved;
        d.current_source_file = untaken.branch.source_file;
        d.addNoteFmt(id, untaken.branch.span, "{s} does not take that branch", .{untaken.branch.what});
        const info = self.program_index.declaration(untaken.declaration);
        d.current_source_file = info.source;
        d.addNoteFmt(id, info.span, "'{s}' is declared here", .{name});
        return true;
    }

    pub fn scopeMemberPending(self: *Lowering, view: resolver_mod.ScopeView, name: []const u8) bool {
        return self.pendingLookup(.{ .scope = view }, name) != null;
    }

    pub fn bareNamePending(self: *Lowering, name: []const u8) bool {
        return self.pendingLookup(null, name) != null;
    }

    pub fn qualifiedMemberVerdict(self: *Lowering, path: []const u8) QualifiedMemberVerdict {
        const from = self.current_source_file orelse self.main_file orelse return .not_qualified;
        return self.qualifiedMemberVerdictFrom(path, from);
    }

    pub fn qualifiedFnMember(self: *Lowering, path: []const u8) ?*const ast.FnDecl {
        return switch (self.qualifiedMemberVerdict(path)) {
            .selected => |sel| self.selectedFunction(sel),
            .not_qualified, .missing, .ambiguous => null,
        };
    }

    /// Reconstruct a dotted name from a pure identifier/field_access chain
    /// (`a.b.C` → "a.b.C"); null if any segment isn't a plain name. The caller
    /// owns and frees the returned slice. Used to resolve a qualified type
    /// prefix written in expression position (`m.Cfg{...}`).
    pub fn qualifiedTypeName(self: *Lowering, node: *const Node) ?[]const u8 {
        var parts = std.ArrayList([]const u8).empty;
        defer parts.deinit(self.alloc);
        var cur = node;
        while (true) {
            switch (cur.data) {
                .field_access => |fa| {
                    parts.append(self.alloc, fa.field) catch return null;
                    cur = fa.object;
                },
                .identifier => |id| {
                    parts.append(self.alloc, id.name) catch return null;
                    break;
                },
                else => return null,
            }
        }
        // `parts` is leaf-first (`[C, b, a]`); join reversed with '.'.
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(self.alloc);
        var i: usize = parts.items.len;
        while (i > 0) {
            i -= 1;
            buf.appendSlice(self.alloc, parts.items[i]) catch return null;
            if (i > 0) buf.append(self.alloc, '.') catch return null;
        }
        return buf.toOwnedSlice(self.alloc) catch return null;
    }

    /// The inner member name when `node` is a namespace-rooted prefix
    /// (`alias.Member`) — the shape a qualified type/static head takes after
    /// stripping the alias. Null when `node` isn't that shape.
    pub fn namespaceRootedMember(self: *Lowering, node: *const Node) ?[]const u8 {
        if (node.data != .field_access) return null;
        const fa = node.data.field_access;
        const root = switch (fa.object.data) {
            .identifier => |id| id.name,
            else => return null,
        };
        // A value binding shadows a same-named namespace alias.
        if (self.scope) |s| {
            if (s.lookup(root) != null) return null;
        }
        if (self.program_index.contains(.global, root)) return null;
        if (self.namespaceAliasTarget(root, node.span) == null) return null;
        return fa.field;
    }

    pub fn isIntEx(self: *Lowering, ty: TypeId) bool {
        return self.module.types.integerLayout(ty) != null;
    }

    /// The integer type a payload-less enum's value IS — its declared backing
    /// type, `i64` when none was written. Null for every other type: a
    /// payload-CARRYING enum is `{tag, payload}`, not a scalar, so no integer
    /// stands for its value.
    pub fn enumBackingType(self: *Lowering, ty: TypeId) ?TypeId {
        if (ty.isBuiltin()) return null;
        const info = self.module.types.get(ty);
        if (info != .@"enum" or info.@"enum".hasPayload()) return null;
        return info.@"enum".tag_type;
    }

    /// Exact value range of an integer type, for literal fits-checks. Null for
    /// non-integers.
    pub fn intLiteralRange(self: *Lowering, ty: TypeId) ?struct { min: i128, max: i128 } {
        const layout = self.module.types.integerLayout(ty) orelse return null;
        return .{ .min = layout.bound(false), .max = layout.bound(true) };
    }

    /// The integer an `i64` constant of type `ty` holds: an unsigned
    /// constant is its bit pattern.
    pub fn intConstantValue(self: *Lowering, value: i64, ty: TypeId) i128 {
        const layout = self.module.types.integerLayout(ty) orelse return value;
        return if (layout.signed) value else @as(u64, @bitCast(value));
    }

    /// Fits-check for a BARE integer literal, whose `value` is the magnitude's
    /// bit pattern.
    pub fn checkIntLiteralMagnitudeFits(self: *Lowering, value: i64, ty: TypeId, span: ast.Span) void {
        self.checkIntLiteralFits(@as(u64, @bitCast(value)), ty, span);
    }

    /// Diagnose an integer constant whose exact `value` cannot be represented
    /// in `ty` (REJECTED PATTERNS: no silent wrap). The constant is still
    /// emitted by the caller so lowering continues and surfaces further errors.
    pub fn checkIntLiteralFits(self: *Lowering, value: i128, ty: TypeId, span: ast.Span) void {
        if (self.cast_operand == .untyped) return;
        const r = self.intLiteralRange(ty) orelse return;
        if (value < r.min or value > r.max) {
            if (self.diagnostics) |d| {
                const tn = self.formatTypeName(ty);
                d.addFmt(.err, span, "integer literal {} does not fit in {s} (range {}..{}) — use an explicit `as {s}` to truncate", .{ value, tn, r.min, r.max, tn });
            }
        }
    }

    /// Diagnose a char literal whose code point cannot be represented in `ty`.
    /// Same range logic as `checkIntLiteralFits`, but a char-specific message:
    /// the value is a code point the user wants to KEEP, so the remedy is a
    /// wider storage type (u32 holds any Unicode scalar), not truncation. The source
    /// `'raw'` is included so the user sees which literal overflowed. The
    /// constant is still emitted by the caller so lowering continues.
    pub fn checkCharLiteralFits(self: *Lowering, cl: ast.CharLiteral, ty: TypeId, span: ast.Span) void {
        if (self.cast_operand == .untyped) return;
        const r = self.intLiteralRange(ty) orelse return;
        if (cl.value < r.min or cl.value > r.max) {
            if (self.diagnostics) |d| {
                const tn = self.formatTypeName(ty);
                d.addFmt(.err, span, "char literal '{s}' (value {}) does not fit in {s} (range {}..{}) — use a wider type such as u32 to hold this code point", .{ cl.raw, cl.value, tn, r.min, r.max });
            }
        }
    }

    /// Operands valid for a scalar numeric op (`+ - * / %`): ints (incl.
    /// custom widths), floats, and SIMD vectors. `.unresolved` returns true so
    /// a type we couldn't infer is never diagnosed — the check only fires on a
    /// concretely incompatible operand (e.g. `string`, a struct, an enum).
    pub fn isArithOperand(self: *Lowering, ty: TypeId) bool {
        if (ty == .unresolved) return true;
        if (self.isIntEx(ty) or isFloat(ty)) return true;
        if (ty.isBuiltin()) return false;
        return switch (self.module.types.get(ty)) {
            .vector => true,
            else => false,
        };
    }

    /// Operands valid for ordering comparisons (`< <= > >=`): numbers
    /// (incl. custom int widths), enums (ordinal), pointers (address
    /// order), bool, and SIMD vectors. NOT strings (no lexicographic `<`
    /// lowering exists) or any other aggregate. `.unresolved` passes so an
    /// un-inferable operand is never falsely diagnosed.
    pub fn isOrderingOperand(self: *Lowering, ty: TypeId) bool {
        if (ty == .unresolved) return true;
        if (self.isIntEx(ty) or isFloat(ty) or ty == .bool) return true;
        if (ty.isBuiltin()) return false;
        return switch (self.module.types.get(ty)) {
            .@"enum", .pointer, .many_pointer, .vector => true,
            else => false,
        };
    }

    /// Operands valid for bitwise/shift ops (`& | ^ << >>`): integers
    /// (incl. custom widths), enums (flags are int-backed), and SIMD
    /// vectors. NOT bool, floats, strings, pointers, or aggregates.
    /// `.unresolved` passes (see `isOrderingOperand`).
    pub fn isBitwiseOperand(self: *Lowering, ty: TypeId) bool {
        if (ty == .unresolved) return true;
        if (self.isIntEx(ty)) return true;
        if (ty.isBuiltin()) return false;
        return switch (self.module.types.get(ty)) {
            .@"enum", .vector => true,
            else => false,
        };
    }

    /// A bool meets only a bool: it converts to and from numbers only explicitly.
    fn isBoolOperand(ty: TypeId) bool {
        return ty == .bool or ty == .unresolved;
    }

    /// Human-readable description of a typed module-const initializer, used in
    /// the typed-const type-mismatch diagnostic. A literal names its kind; a
    /// const-expression is described by its inferred type category, so the
    /// message is accurate for `N : string : M + 2` ("an integer expression")
    /// as well as for `N : string : 4` ("an integer literal").
    pub fn initializerDescription(self: *Lowering, node: *const Node) []const u8 {
        return switch (node.data) {
            .int_literal => "an integer literal",
            .float_literal => "a float literal",
            .bool_literal => "a boolean literal",
            .string_literal => "a string literal",
            .char_literal => "a char literal",
            .null_literal => "null",
            .undef_literal => "'---'",
            else => self.constExprDescription(self.inferExprType(node)),
        };
    }

    fn constExprDescription(self: *Lowering, init_ty: TypeId) []const u8 {
        if (self.isIntEx(init_ty)) return "an integer expression";
        if (isFloat(init_ty)) return "a floating-point expression";
        if (init_ty == .bool) return "a boolean expression";
        if (init_ty == .string or init_ty == .string_z) return "a string expression";
        return "an expression of an incompatible type";
    }

    /// The type an operand carries into an op: an optional shows the payload,
    /// which is what lowering unwraps it to.
    pub fn operandType(self: *Lowering, ty: TypeId) TypeId {
        var cur = ty;
        while (!cur.isBuiltin()) {
            const info = self.module.types.get(cur);
            if (info != .optional) break;
            cur = info.optional.child;
        }
        return cur;
    }

    /// Reject a scalar op whose operands are incompatible with it (e.g.
    /// `i64 + string`, `[*]i32 + i64`, `i64 & string`). The result type is
    /// derived from the LHS, so without this the op lowers as `<op> : <lhs>`
    /// and either reinterprets the RHS bytes (arithmetic / bitwise → garbage)
    /// or feeds mismatched LLVM types to `icmp` (ordering → verifier failure).
    /// True when the pairing was diagnosed.
    pub fn diagOperandTypes(self: *Lowering, op: ast.BinaryOp.Op, lhs_ty: TypeId, rhs_ty: TypeId, span: ast.Span) bool {
        if (self.operandsFit(op, lhs_ty, rhs_ty)) return false;
        const d = self.diagnostics orelse return true;
        const beside_bool: ?TypeId = if (lhs_ty == .bool) rhs_ty else if (rhs_ty == .bool) lhs_ty else null;
        if (beside_bool) |ty| if (self.coercionResolver().isNumericScalar(ty) and self.operandsFit(op, ty, ty)) {
            d.addFmt(.err, span, "cannot apply '{s}' to operands of type '{s}' and '{s}'; use an explicit cast (`as {s}`)", .{
                binOpSymbol(op), self.formatTypeName(lhs_ty), self.formatTypeName(rhs_ty), self.formatTypeName(ty),
            });
            return true;
        };
        d.addFmt(.err, span, "cannot apply '{s}' to operands of type '{s}' and '{s}'", .{
            binOpSymbol(op), self.formatTypeName(lhs_ty), self.formatTypeName(rhs_ty),
        });
        return true;
    }

    fn operandsFit(self: *Lowering, op: ast.BinaryOp.Op, lhs_ty: TypeId, rhs_ty: TypeId) bool {
        return switch (op) {
            .add, .sub, .mul, .div, .mod => self.isArithOperand(lhs_ty) and self.isArithOperand(rhs_ty),
            .lt, .lte, .gt, .gte => self.isOrderingOperand(lhs_ty) and self.isOrderingOperand(rhs_ty),
            .bit_and, .bit_or, .bit_xor => (self.isBitwiseOperand(lhs_ty) and self.isBitwiseOperand(rhs_ty)) or
                (isBoolOperand(lhs_ty) and isBoolOperand(rhs_ty)),
            .shl, .shr => self.isBitwiseOperand(lhs_ty) and self.isBitwiseOperand(rhs_ty),
            else => true,
        };
    }

    pub fn binOpSymbol(op: ast.BinaryOp.Op) []const u8 {
        return switch (op) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .mod => "%",
            .eq => "==",
            .neq => "!=",
            .lt => "<",
            .lte => "<=",
            .gt => ">",
            .gte => ">=",
            .and_op => "and",
            .or_op => "or",
            .bit_and => "&",
            .bit_or => "|",
            .bit_xor => "^",
            .shl => "<<",
            .shr => ">>",
            .in_op => "in",
            .is_op => "is",
        };
    }

    pub fn typeBitsEx(self: *Lowering, ty: TypeId) u32 {
        if (self.module.types.integerLayout(ty)) |layout| return layout.width;
        return switch (ty) {
            .bool => 1,
            .f32 => 32,
            .f64 => 64,
            else => 0,
        };
    }

    // --- lower/error.zig (lower_error) ---
    pub const getTraceFids = lower_error.getTraceFids;
    pub const tracesEnabled = lower_error.tracesEnabled;
    pub const emitTracePush = lower_error.emitTracePush;
    pub const emitTraceClear = lower_error.emitTraceClear;
    pub const placeholderTraceFrame = lower_error.placeholderTraceFrame;
    pub const errorSetTypeOf = lower_error.errorSetTypeOf;
    pub const lowerErrorPayload = lower_error.lowerErrorPayload;
    pub const qualifiedErrorSet = lower_error.qualifiedErrorSet;
    pub const qualifiedErrorMember = lower_error.qualifiedErrorMember;
    pub const composedChannel = lower_error.composedChannel;
    pub const slotReturnType = lower_error.slotReturnType;
    pub const checkSlotChannel = lower_error.checkSlotChannel;
    pub const literalTagName = lower_error.literalTagName;
    pub const raisedMember = lower_error.raisedMember;
    pub const raisedChannel = lower_error.raisedChannel;
    pub const emitErrorKeywordMember = lower_error.emitErrorKeywordMember;
    pub const emitAmbiguousMember = lower_error.emitAmbiguousMember;
    pub const lowerErrorMemberConstruction = lower_error.lowerErrorMemberConstruction;
    pub const tryLowerErrorSetEquality = lower_error.tryLowerErrorSetEquality;
    pub const effectiveReturnType = lower_error.effectiveReturnType;
    pub const errorChannelOf = lower_error.errorChannelOf;
    pub const channelIsOpen = lower_error.channelIsOpen;
    pub const channelIsDyn = lower_error.channelIsDyn;
    pub const channelIsPlaceholder = lower_error.channelIsPlaceholder;
    pub const checkErrorSetSubset = lower_error.checkErrorSetSubset;
    pub const checkErrorSetValueCoercion = lower_error.checkErrorSetValueCoercion;
    pub const errorSetValueRetypeIsLegal = lower_error.errorSetValueRetypeIsLegal;
    pub const diagTagsNotInSet = lower_error.diagTagsNotInSet;
    pub const lowerRaise = lower_error.lowerRaise;
    pub const lowerFailableSuccessReturn = lower_error.lowerFailableSuccessReturn;
    pub const coercePureFailableReturn = lower_error.coercePureFailableReturn;
    pub const buildFailableTuple = lower_error.buildFailableTuple;
    pub const failableSuccessType = lower_error.failableSuccessType;
    pub const failableReturnTarget = lower_error.failableReturnTarget;
    pub const extractSuccessValue = lower_error.extractSuccessValue;
    pub const extractErrorSlot = lower_error.extractErrorSlot;
    pub const emitTupleRet = lower_error.emitTupleRet;
    pub const diagRaiseNotFailable = lower_error.diagRaiseNotFailable;
    pub const lowerCallerSite = lower_error.lowerCallerSite;
    pub const sourceSiteType = lower_error.sourceSiteType;
    pub const sourceSiteValue = lower_error.sourceSiteValue;
    pub const mainDir = lower_error.mainDir;
    pub const sourceForFile = lower_error.sourceForFile;
    pub const currentFunctionName = lower_error.currentFunctionName;
    pub const lowerTry = lower_error.lowerTry;
    pub const catchAttempted = lower_error.catchAttempted;
    pub const errorExit = lower_error.errorExit;
    pub const emitErrorReturn = lower_error.emitErrorReturn;
    pub const diagTryNotFailable = lower_error.diagTryNotFailable;
    pub const lowerCatch = lower_error.lowerCatch;
    pub const finishCatchHandler = lower_error.finishCatchHandler;
    pub const runCatchBody = lower_error.runCatchBody;
    pub const checkEscapeWidening = lower_error.checkEscapeWidening;
    pub const astChannelNode = lower_error.astChannelNode;
    pub const astChannelIsInferred = lower_error.astChannelIsInferred;
    pub const declaredChannelTags = lower_error.declaredChannelTags;
    pub const edgeCalleeDecl = lower_error.edgeCalleeDecl;
    pub const withInferredChannel = lower_error.withInferredChannel;
    pub const materialiseInferredChannel = lower_error.materialiseInferredChannel;
    pub const materialiseDynChannel = lower_error.materialiseDynChannel;
    pub const inferredErrorSet = lower_error.inferredErrorSet;
    pub const convergeInferredErrorSets = lower_error.convergeInferredErrorSets;
    pub const containsTag = lower_error.containsTag;
    pub const convergeClosureShapeSets = lower_error.convergeClosureShapeSets;
    pub const recordClosureShape = lower_error.recordClosureShape;
    pub const calleeEscapeTags = lower_error.calleeEscapeTags;
    pub const unionShapeTags = lower_error.unionShapeTags;
    pub const closureShapeKey = lower_error.closureShapeKey;
    pub const returnValuePart = lower_error.returnValuePart;
    pub const shapeKeyOfCallee = lower_error.shapeKeyOfCallee;
    pub const convergedCallableChannel = lower_error.convergedCallableChannel;

    // --- lower/comptime.zig (lower_comptime) ---
    pub const SelectedConst = lower_comptime.SelectedConst;
    pub const evalComptimeValue = lower_comptime.evalComptimeValue;
    pub const comptimeValueType = lower_comptime.comptimeValueType;
    pub const reportMissingComptimeField = lower_comptime.reportMissingComptimeField;
    pub const comptimeStructType = lower_comptime.comptimeStructType;
    pub const foldComptimeStructField = lower_comptime.foldComptimeStructField;
    pub const evalComptimeCondition = lower_comptime.evalComptimeCondition;
    pub const evalComptimeMatch = lower_comptime.evalComptimeMatch;
    pub const selectComptimeArm = lower_comptime.selectComptimeArm;
    pub const compareComptimeValue = lower_comptime.compareComptimeValue;
    pub const evalStaticTypeMatch = lower_comptime.evalStaticTypeMatch;
    pub const selectInlineMatch = lower_comptime.selectInlineMatch;
    pub const isStaticMatch = lower_comptime.isStaticMatch;
    pub const staticTypeMatchesCategory = lower_comptime.staticTypeMatchesCategory;
    pub const isErasedProtocolType = lower_comptime.isErasedProtocolType;
    pub const evalComptimeInt = lower_comptime.evalComptimeInt;
    pub const evalComptimeString = lower_comptime.evalComptimeString;
    pub const evalComptimeType = lower_comptime.evalComptimeType;
    pub const evalComptimeTypeBody = lower_comptime.evalComptimeTypeBody;
    pub const evalComptimeTypeList = lower_comptime.evalComptimeTypeList;
    pub const registerComptimeTypeList = lower_comptime.registerComptimeTypeList;
    pub const registerComptimeTypeListAlias = lower_comptime.registerComptimeTypeListAlias;
    pub const runComptimeTypeFunc = lower_comptime.runComptimeTypeFunc;
    pub const renameNominalType = lower_comptime.renameNominalType;
    pub const lowerComptimeGlobal = lower_comptime.lowerComptimeGlobal;
    pub const createRunInitializer = lower_comptime.createRunInitializer;
    pub const createGlobalBuilder = lower_comptime.createGlobalBuilder;
    pub const runGlobalType = lower_comptime.runGlobalType;
    pub const lowerComptimeSideEffect = lower_comptime.lowerComptimeSideEffect;
    pub const lowerComptimeCall = lower_comptime.lowerComptimeCall;
    pub const lowerComptimeUfcsCall = lower_comptime.lowerComptimeUfcsCall;
    pub const lowerComptimeMethodCallArgs = lower_comptime.lowerComptimeMethodCallArgs;
    pub const bindComptimeValueParams = lower_comptime.bindComptimeValueParams;
    pub const recordComptimeTag = lower_comptime.recordComptimeTag;
    pub const recordComptimeValueRef = lower_comptime.recordComptimeValueRef;
    pub const bindEnumValueParam = lower_comptime.bindEnumValueParam;
    pub const bindPayloadEnumValueParam = lower_comptime.bindPayloadEnumValueParam;
    pub const enumHasVariant = lower_comptime.enumHasVariant;
    pub const comptimeValueRefNamed = lower_comptime.comptimeValueRefNamed;
    pub const lowerInlineComptime = lower_comptime.lowerInlineComptime;
    pub const lowerInsertExpr = lower_comptime.lowerInsertExpr;
    pub const lowerInsertExprValue = lower_comptime.lowerInsertExprValue;
    pub const lowerComptimeDeps = lower_comptime.lowerComptimeDeps;
    pub const substituteComptimeNodes = lower_comptime.substituteComptimeNodes;
    pub const createComptimeFunction = lower_comptime.createComptimeFunction;
    pub const createComptimeFunctionWithPrelude = lower_comptime.createComptimeFunctionWithPrelude;
    pub const constExprValue = lower_comptime.constExprValue;
    pub const constCastValue = lower_comptime.constCastValue;
    pub const constStringLiteral = lower_comptime.constStringLiteral;
    pub const someConstant = lower_comptime.someConstant;
    pub const nullConstant = lower_comptime.nullConstant;
    pub const constantPayload = lower_comptime.constantPayload;
    pub const constArrayLiteral = lower_comptime.constArrayLiteral;
    pub const constArrayGlobal = lower_comptime.constArrayGlobal;
    pub const defaultConstant = lower_comptime.defaultConstant;
    pub const nullAnyConstant = lower_comptime.nullAnyConstant;
    pub const constDefault = lower_comptime.constDefault;
    pub const recordInstanceDefaults = lower_comptime.recordInstanceDefaults;
    pub const evaluate = lower_comptime.evaluate;
    pub const buildConfig = lower_comptime.buildConfig;
    pub const constStructLiteral = lower_comptime.constStructLiteral;
    pub const buildsUnfoldable = lower_comptime.buildsUnfoldable;
    pub const unfoldablePart = lower_comptime.unfoldablePart;
    pub const constUnfoldableLiteral = lower_comptime.constUnfoldableLiteral;
    pub const constEnumLiteral = lower_comptime.constEnumLiteral;
    pub const constQualifiedVariant = lower_comptime.constQualifiedVariant;
    pub const foldSourceConstInt = lower_comptime.foldSourceConstInt;
    pub const foldSourceConstFloat = lower_comptime.foldSourceConstFloat;
    pub const sourceConstIsFloatTyped = lower_comptime.sourceConstIsFloatTyped;
    pub const selectQualifiedConst = lower_comptime.selectQualifiedConst;
    pub const foldQualifiedConstInt = lower_comptime.foldQualifiedConstInt;
    pub const foldQualifiedConstFloat = lower_comptime.foldQualifiedConstFloat;
    pub const qualifiedConstIsFloatTyped = lower_comptime.qualifiedConstIsFloatTyped;
    pub const foldQualifiedConstNodeInt = lower_comptime.foldQualifiedConstNodeInt;
    pub const foldQualifiedConstNodeFloat = lower_comptime.foldQualifiedConstNodeFloat;
    pub const qualifiedConstNodeIsFloatTyped = lower_comptime.qualifiedConstNodeIsFloatTyped;
    pub const comptimeIntNamed = lower_comptime.comptimeIntNamed;
    pub const selectModuleConst = lower_comptime.selectModuleConst;
    pub const GlobalAuthor = lower_comptime.GlobalAuthor;
    pub const selectGlobalAuthor = lower_comptime.selectGlobalAuthor;
    pub const lookupGlobal = lower_comptime.lookupGlobal;
    pub const authorGlobal = lower_comptime.authorGlobal;
    pub const selectedGlobalType = lower_comptime.selectedGlobalType;
    pub const visibleAuthor = lower_comptime.visibleAuthor;
    pub const foldConstAggLen = lower_comptime.foldConstAggLen;
    pub const foldFieldInt = lower_comptime.foldFieldInt;
    pub const foldConstArrayElem = lower_comptime.foldConstArrayElem;
    pub const foldConstStructField = lower_comptime.foldConstStructField;
    pub const resolveGlobalRef = lower_comptime.resolveGlobalRef;
    pub const globalValueRef = lower_comptime.globalValueRef;
    pub const sourceModuleConst = lower_comptime.sourceModuleConst;
    pub const pinConstEnvironment = lower_comptime.pinConstEnvironment;
    pub const pinConstValue = lower_comptime.pinConstValue;
    pub const foldComptimeFloatInit = lower_comptime.foldComptimeFloatInit;

    // --- lower/stmt.zig (lower_stmt) ---
    pub const lowerBlock = lower_stmt.lowerBlock;
    pub const declareLocalTypes = lower_stmt.declareLocalTypes;
    pub const lowerInlineBranch = lower_stmt.lowerInlineBranch;
    pub const lowerBlockValue = lower_stmt.lowerBlockValue;
    pub const TailDemand = lower_stmt.TailDemand;
    pub const BodyTail = lower_stmt.BodyTail;
    pub const bodyDemand = lower_stmt.bodyDemand;
    pub const lowerDemandedBody = lower_stmt.lowerDemandedBody;
    pub const lowerFunctionBody = lower_stmt.lowerFunctionBody;
    pub const ExitForm = lower_stmt.ExitForm;
    pub const emitBodyExit = lower_stmt.emitBodyExit;
    pub const expressionDiverged = lower_stmt.expressionDiverged;
    pub const bindNamedReturnSlots = lower_stmt.bindNamedReturnSlots;
    pub const synthesizeNamedReturn = lower_stmt.synthesizeNamedReturn;
    pub const validateMultiReturn = lower_stmt.validateMultiReturn;
    pub const tryLowerAsExpr = lower_stmt.tryLowerAsExpr;
    pub const lowerStmt = lower_stmt.lowerStmt;
    pub const lowerJump = lower_stmt.lowerJump;
    pub const lowerRead = lower_stmt.lowerRead;
    pub const lowerVarDecl = lower_stmt.lowerVarDecl;
    pub const bindVoidParam = lower_stmt.bindVoidParam;
    pub const refuseVoidParam = lower_stmt.refuseVoidParam;
    pub const lowerLocalFnDecl = lower_stmt.lowerLocalFnDecl;
    pub const lowerConstDecl = lower_stmt.lowerConstDecl;
    pub const lowerReturn = lower_stmt.lowerReturn;
    pub const lowerAssignment = lower_stmt.lowerAssignment;
    pub const fieldLvalueResolve = lower_stmt.fieldLvalueResolve;
    pub const fieldLvaluePtr = lower_stmt.fieldLvaluePtr;
    pub const fieldLvalueMention = lower_stmt.fieldLvalueMention;
    pub const FieldLvalueMention = lower_stmt.FieldLvalueMention;
    pub const storeSwizzle = lower_stmt.storeSwizzle;
    pub const lowerUnionLiteral = lower_stmt.lowerUnionLiteral;
    pub const checkUnionLiteral = lower_stmt.checkUnionLiteral;
    pub const diagPayloadVariantWrite = lower_stmt.diagPayloadVariantWrite;
    pub const lowerExprAsPtr = lower_stmt.lowerExprAsPtr;
    pub const nonstoreAddress = lower_stmt.nonstoreAddress;
    pub const rootIsConstant = lower_stmt.rootIsConstant;
    pub const constantRoot = lower_stmt.constantRoot;
    pub const storeOrCompound = lower_stmt.storeOrCompound;
    pub const emitCompoundOp = lower_stmt.emitCompoundOp;
    pub const Place = lower_stmt.Place;
    pub const placeType = lower_stmt.placeType;
    pub const loadPlace = lower_stmt.loadPlace;
    pub const storePlace = lower_stmt.storePlace;
    pub const lowerPlaceRmw = lower_stmt.lowerPlaceRmw;
    pub const qualifiedGlobalHasStorage = lower_stmt.qualifiedGlobalHasStorage;
    pub const fieldCall = lower_call.fieldCall;
    pub const fieldProjection = lower_call.fieldProjection;
    pub const resolveFieldPlace = lower_call.resolveFieldPlace;
    pub const lowerFieldPlace = lower_call.lowerFieldPlace;
    pub const resolveMutablePlace = lower_stmt.resolveMutablePlace;
    pub const diagEnclosingRootWrite = lower_stmt.diagEnclosingRootWrite;
    pub const diagConstRootWrite = lower_stmt.diagConstRootWrite;
    pub const diagContextRootWrite = lower_stmt.diagContextRootWrite;
    pub const diagNonstoreRootWrite = lower_stmt.diagNonstoreRootWrite;
    pub const recoveryRoot = lower_stmt.recoveryRoot;
    pub const noteStorageWrite = lower_stmt.noteStorageWrite;
    pub const diagDecrementTarget = lower_stmt.diagDecrementTarget;
    pub const diagDecrementNonInteger = lower_stmt.diagDecrementNonInteger;
    pub const lowerMultiAssign = lower_stmt.lowerMultiAssign;
    pub const lowerDestructureDecl = lower_stmt.lowerDestructureDecl;
    pub const lowerPush = lower_stmt.lowerPush;
    pub const lowerDefer = lower_stmt.lowerDefer;
    pub const emitBlockDefers = lower_stmt.emitBlockDefers;
    pub const emitLoopExitDefers = lower_stmt.emitLoopExitDefers;
    pub const lowerCleanupBody = lower_stmt.lowerCleanupBody;
    pub const emitDefers = lower_stmt.emitDefers;

    // --- lower/control_flow.zig (lower_control_flow) ---
    pub const lowerIfExpr = lower_control_flow.lowerIfExpr;
    pub const thenBranchType = lower_control_flow.thenBranchType;
    pub const armStaticallyDiverges = lower_control_flow.armStaticallyDiverges;
    pub const armYieldsVoid = lower_control_flow.armYieldsVoid;
    pub const armContributesNull = lower_control_flow.armContributesNull;
    pub const matchContributesNull = lower_control_flow.matchContributesNull;
    pub const setMergeParamType = lower_control_flow.setMergeParamType;
    pub const narrowableLocal = lower_control_flow.narrowableLocal;
    pub const nullCmpBinding = lower_control_flow.nullCmpBinding;
    pub const collectPresentIfTrue = lower_control_flow.collectPresentIfTrue;
    pub const collectPresentIfFalse = lower_control_flow.collectPresentIfFalse;
    pub const lowerShortCircuitRhs = lower_control_flow.lowerShortCircuitRhs;
    pub const exposeAddress = lower_control_flow.exposeAddress;
    pub const exposeAddressOf = lower_control_flow.exposeAddressOf;
    pub const endExposedProofs = lower_control_flow.endExposedProofs;
    pub const endLoopProofs = lower_control_flow.endLoopProofs;
    pub const endCleanupProofs = lower_control_flow.endCleanupProofs;
    pub const endBuildBlockProofs = lower_control_flow.endBuildBlockProofs;
    pub const narrowSnapshot = lower_control_flow.narrowSnapshot;
    pub const narrowSet = lower_control_flow.narrowSet;
    pub const narrowRestore = lower_control_flow.narrowRestore;
    pub const narrowMergeSideBranch = lower_control_flow.narrowMergeSideBranch;
    pub const applyNarrowing = lower_control_flow.applyNarrowing;
    pub const proofReaches = lower_control_flow.proofReaches;
    pub const openCall = lower_control_flow.openCall;
    pub const enterArgument = lower_control_flow.enterArgument;
    pub const leaveArgument = lower_control_flow.leaveArgument;
    pub const tryConstBoolCondition = lower_control_flow.tryConstBoolCondition;
    pub const staticBranchOutcome = @import("lower/cpu.zig").staticBranchOutcome;
    pub const cpuArch = @import("lower/cpu.zig").cpuArch;
    pub const staticIsCondition = lower_control_flow.staticIsCondition;
    pub const lowerWhile = lower_control_flow.lowerWhile;
    pub const listView = lower_control_flow.listView;
    pub const lowerFor = lower_control_flow.lowerFor;
    pub const lowerInlineRangeFor = lower_control_flow.lowerInlineRangeFor;
    pub const lowerMatch = lower_control_flow.lowerMatch;
    pub const lowerBreak = lower_control_flow.lowerBreak;
    pub const lowerContinue = lower_control_flow.lowerContinue;
    pub const freshBlock = lower_control_flow.freshBlock;
    pub const freshBlockWithParams = lower_control_flow.freshBlockWithParams;
    pub const currentBlockHasTerminator = lower_control_flow.currentBlockHasTerminator;
    pub const ensureTerminator = lower_control_flow.ensureTerminator;

    // --- lower/decl.zig (lower_decl) ---
    pub const checkInfiniteSize = lower_decl.checkInfiniteSize;
    pub const dfsByValueCycle = lower_decl.dfsByValueCycle;
    pub const poisonAggregateField = lower_decl.poisonAggregateField;
    pub const diagInfiniteSize = lower_decl.diagInfiniteSize;
    pub const SelectedFunc = lower_decl.SelectedFunc;
    pub const BareCallee = lower_decl.BareCallee;
    pub const VisibleStructAuthor = lower_decl.VisibleStructAuthor;
    pub const lowerRoot = lower_decl.lowerRoot;
    pub const validateMainSignature = lower_decl.validateMainSignature;
    pub const validateJniOnLoadSignature = lower_decl.validateJniOnLoadSignature;
    pub const checkRequiredEntryPoints = lower_decl.checkRequiredEntryPoints;
    pub const injectComptimeConstants = lower_decl.injectComptimeConstants;
    pub const findVariantIndex = lower_decl.findVariantIndex;
    pub const lowerDeferredTypeFns = lower_decl.lowerDeferredTypeFns;
    pub const lowerDecls = lower_decl.lowerDecls;
    pub const adoptContextMode = lower_decl.adoptContextMode;
    pub const collectContextExtensions = lower_context_ext.collectContextExtensions;
    pub const assembleContext = lower_context_ext.assembleContext;
    pub const assembleContextEarly = lower_context_ext.assembleContextEarly;
    pub const readsContext = lower_context_ext.readsContext;
    pub const defaultContextValue = lower_context_ext.defaultContextValue;
    pub const registerBorrowedDefaultGlobals = lower_context_ext.registerBorrowedDefaultGlobals;
    pub const declareDefaultFunctions = lower_context_ext.declareDefaultFunctions;
    pub const assembleContextIfReady = lower_context_ext.assembleContextIfReady;
    pub const contextExtensionDefault = lower_context_ext.contextExtensionDefault;
    pub const hasContextExtension = lower_context_ext.hasContextExtension;
    pub const contextFieldByName = lower_context_ext.contextFieldByName;
    pub const noteRegisteredContextFields = lower_context_ext.noteRegisteredContextFields;
    pub const funcWantsImplicitCtx = lower_decl.funcWantsImplicitCtx;
    pub const fnPtrTypeWantsCtx = lower_decl.fnPtrTypeWantsCtx;
    pub const scanDecls = lower_decl.scanDecls;
    pub const settleJuxtaposition = lower_juxtaposition.settle;
    pub const settleModuleJuxtapositions = lower_juxtaposition.settleModuleFront;
    pub const settleStatementJuxtapositions = lower_juxtaposition.settleStatement;
    pub const expandModuleDrivers = lower_expand.expandModuleDrivers;
    pub const registerConstAliases = lower_decl.registerConstAliases;
    pub const registerLiteralModuleConsts = lower_decl.registerLiteralModuleConsts;
    pub const registerTypedModuleConst = lower_decl.registerTypedModuleConst;
    pub const registerConstArrayGlobal = lower_decl.registerConstArrayGlobal;
    pub const maybeRegisterConstStructGlobal = lower_decl.maybeRegisterConstStructGlobal;
    pub const typedConstInitFits = lower_decl.typedConstInitFits;
    pub const constExprInitFits = lower_decl.constExprInitFits;
    pub const registerTopLevelGlobal = lower_decl.registerTopLevelGlobal;
    pub const registerGlobalAhead = lower_decl.registerGlobalAhead;
    pub const globalInitValue = lower_decl.globalInitValue;
    pub const constFuncRef = lower_decl.constFuncRef;
    pub const globalInitValuePayload = lower_decl.globalInitValuePayload;
    pub const diagnoseNonConstGlobal = lower_decl.diagnoseNonConstGlobal;
    pub const resolveForwardIdentifierAliases = lower_decl.resolveForwardIdentifierAliases;
    pub const declareFunction = lower_decl.declareFunction;
    pub const isVisible = lower_decl.isVisible;
    pub const visibleOverEdges = lower_decl.visibleOverEdges;
    pub const isCImportVisible = lower_decl.isCImportVisible;
    pub const isNameVisible = lower_decl.isNameVisible;
    pub const lazyLowerFunction = lower_decl.lazyLowerFunction;
    pub const lowerFunctionBodyInto = lower_decl.lowerFunctionBodyInto;
    pub const lowerFunction = lower_decl.lowerFunction;
    pub const lowerMainAndComptime = lower_decl.lowerMainAndComptime;
    pub const lowerRetainedSameNameAuthors = lower_decl.lowerRetainedSameNameAuthors;
    pub const selectCallableAuthor = lower_decl.selectCallableAuthor;
    pub const callableAuthorFn = lower_decl.callableAuthorFn;
    pub const authorNamesNoType = lower_decl.authorNamesNoType;
    pub const constAuthorType = lower_decl.constAuthorType;
    pub const CallableKinds = lower_decl.CallableKinds;
    pub const selectNominalLeaf = lower_decl.selectNominalLeaf;
    pub const typeNodeLeavesReady = lower_decl.typeNodeLeavesReady;
    pub const isNamedTypeKind = lower_decl.isNamedTypeKind;
    pub const namedRefTid = lower_decl.namedRefTid;
    pub const nameAuthoredAsTypeAnywhere = lower_decl.nameAuthoredAsTypeAnywhere;
    pub const recordLocalTypeName = lower_decl.recordLocalTypeName;
    pub const localTypeInSource = lower_decl.localTypeInSource;
    pub const localTypeInAnySource = lower_decl.localTypeInAnySource;
    pub const resolveNominalLeaf = lower_decl.resolveNominalLeaf;
    pub const nominalLeafType = lower_decl.nominalLeafType;
    pub const fnDeclOfRaw = lower_decl.fnDeclOfRaw;
    pub const structDeclOfRaw = lower_decl.structDeclOfRaw;
    pub const structMethodFn = lower_decl.structMethodFn;
    pub const accessorEffName = lower_decl.accessorEffName;
    pub const accessorNameMatches = lower_decl.accessorNameMatches;
    pub const setter_eff_suffix = lower_decl.setter_eff_suffix;
    pub const selectedFuncId = lower_decl.selectedFuncId;
    pub const bareAuthorFuncId = lower_decl.bareAuthorFuncId;
    pub const putTypeAlias = lower_decl.putTypeAlias;
    pub const putModuleConst = lower_decl.putModuleConst;
    pub const putGlobal = lower_decl.putGlobal;
    pub const dropModuleConst = lower_decl.dropModuleConst;
    pub const declId = lower_decl.declId;
    pub const declIdOf = lower_decl.declIdOf;
    pub const declFuncId = lower_decl.declFuncId;
    pub const stubFuncId = lower_decl.stubFuncId;
    pub const bindDeclFuncId = lower_decl.bindDeclFuncId;
    pub const numericConstValue = lower_decl.numericConstValue;
    pub const emitModuleConst = lower_decl.emitModuleConst;

    // --- lower/nominal.zig (lower_nominal) ---
    pub const registerErrorSetDecl = lower_nominal.registerErrorSetDecl;
    pub const PlainStructMethod = lower_nominal.PlainStructMethod;
    pub const StaticStructHead = lower_nominal.StaticStructHead;
    pub const registerStructDecl = lower_nominal.registerStructDecl;
    pub const refuseTypeMembers = lower_nominal.refuseTypeMembers;
    pub const checkInferredFields = lower_nominal.checkInferredFields;
    pub const typeWaitingFields = lower_nominal.typeWaitingFields;
    pub const settleFieldTypes = lower_nominal.settleFieldTypes;
    pub const refuseUnexplainedFields = lower_nominal.refuseUnexplainedFields;
    pub const holdsUntypedField = lower_nominal.holdsUntypedField;
    pub const settleLayout = lower_nominal.settleLayout;
    pub const reserveStructLayout = lower_nominal.reserveStructLayout;
    pub const staticStructHead = lower_nominal.staticStructHead;
    pub const hasPlainStructAuthor = lower_nominal.hasPlainStructAuthor;
    pub const methodSetIsKnown = lower_nominal.methodSetIsKnown;
    pub const plainStructOwnerType = lower_nominal.plainStructOwnerType;
    pub const plainStructMethod = lower_nominal.plainStructMethod;
    pub const plainStructAdoptableMethod = lower_nominal.plainStructAdoptableMethod;
    pub const plainStructMethodName = lower_nominal.plainStructMethodName;
    pub const plainStructMethodSource = lower_nominal.plainStructMethodSource;
    pub const ensurePlainStructMethodLowered = lower_nominal.ensurePlainStructMethodLowered;
    pub const followAliasChain = lower_nominal.followAliasChain;
    pub const nameAuthor = lower_nominal.nameAuthor;
    pub const registerEnumDecl = lower_nominal.registerEnumDecl;
    pub const refuseIllegalElseMember = lower_nominal.refuseIllegalElseMember;
    pub const refuseIllegalTags = lower_nominal.refuseIllegalTags;
    pub const registerUnionDecl = lower_nominal.registerUnionDecl;
    pub const qualifyAnonType = lower_nominal.qualifyAnonType;
    pub const nominalIdOf = lower_nominal.nominalIdOf;
    pub const stampNominalId = lower_nominal.stampNominalId;
    pub const reserveShadowStructSlot = lower_nominal.reserveShadowStructSlot;
    pub const reserveShadowEnumSlot = lower_nominal.reserveShadowEnumSlot;
    pub const reserveShadowUnionSlot = lower_nominal.reserveShadowUnionSlot;
    pub const reserveShadowErrorSetSlot = lower_nominal.reserveShadowErrorSetSlot;
    pub const reserveShadowProtocolSlot = lower_nominal.reserveShadowProtocolSlot;
    pub const reserveShadowOpenSetSlot = lower_nominal.reserveShadowOpenSetSlot;
    pub const topLevelTypeDecl = lower_nominal.topLevelTypeDecl;
    pub const reserveShadowSlot = lower_nominal.reserveShadowSlot;
    pub const reserveLocalTypeSlot = lower_nominal.reserveLocalTypeSlot;
    pub const internNamedTypeDecl = lower_nominal.internNamedTypeDecl;
    pub const existingFirstAuthorSlot = lower_nominal.existingFirstAuthorSlot;
    pub const adoptsForwardStructStub = lower_nominal.adoptsForwardStructStub;
    pub const shadowNominalId = lower_nominal.shadowNominalId;
    pub const authorNominalId = lower_nominal.authorNominalId;
    pub const declIdentityName = lower_nominal.declIdentityName;
    pub const nameHasTypeAuthor = lower_nominal.nameHasTypeAuthor;
    pub const nameHasMultipleTypeAuthors = lower_nominal.nameHasMultipleTypeAuthors;
    pub const rawNamedTypePtr = lower_nominal.rawNamedTypePtr;
    pub const buildGenericStructTemplate = lower_nominal.buildGenericStructTemplate;
    pub const qualifiedStructTemplate = lower_nominal.qualifiedStructTemplate;
    pub const aliasedStructTemplate = lower_nominal.aliasedStructTemplate;
    pub const aliasedFnDecl = lower_nominal.aliasedFnDecl;
    pub const qualifiedMemberMissing = lower_nominal.qualifiedMemberMissing;
    pub const bareVisibleStructDecl = lower_nominal.bareVisibleStructDecl;
    pub const bareVisibleStructTemplate = lower_nominal.bareVisibleStructTemplate;
    pub const unregisteredGenericStructTemplate = lower_nominal.unregisteredGenericStructTemplate;
    pub const registerGenericStructAlias = lower_nominal.registerGenericStructAlias;

    // --- lower/protocol.zig (lower_protocol) ---
    pub const ProjectionPosition = lower_pack.ProjectionPosition;
    pub const PackProjection = lower_pack.PackProjection;
    pub const registerProtocolDecl = lower_protocol.registerProtocolDecl;
    pub const instantiateParamProtocol = lower_protocol.instantiateParamProtocol;
    pub const lookupProtocolArg = lower_protocol.lookupProtocolArg;
    pub const lookupProtocolField = lower_protocol.lookupProtocolField;
    pub const isProtocolType = lower_protocol.isProtocolType;
    pub const getProtocolInfo = lower_protocol.getProtocolInfo;
    pub const isProtocolConstraint = lower_protocol.isProtocolConstraint;
    pub const getOrCreateThunks = lower_protocol.getOrCreateThunks;
    pub const emitDefaultContextGlobal = lower_protocol.emitDefaultContextGlobal;
    pub const emitDefaultContextGlobalEarly = lower_protocol.emitDefaultContextGlobalEarly;
    pub const unregisteredBorrowedGlobal = lower_protocol.unregisteredBorrowedGlobal;
    pub const protocolErasureConst = lower_protocol.protocolErasureConst;
    pub const protocolGlobalInit = lower_protocol.protocolGlobalInit;
    pub const createProtocolThunk = lower_protocol.createProtocolThunk;
    pub const protocolDefaultDispatchDomain = lower_protocol.protocolDefaultDispatchDomain;
    pub const buildProtocolValue = lower_protocol.buildProtocolValue;
    pub const emitProtocolDispatch = lower_protocol.emitProtocolDispatch;
    pub const refuseProtocolAssertTargetOnAny = lower_protocol.refuseProtocolAssertTargetOnAny;
    pub const lowerInterfaceErasure = lower_protocol.lowerInterfaceErasure;
    pub const refuseValuelessProtocol = lower_protocol.refuseValuelessProtocol;
    pub const refuseNonConformer = lower_protocol.refuseNonConformer;
    /// The declared-signature comparison pair, shared by protocol conformance and
    /// open-set member admission: both ask whether an implementation answers at
    /// the types a declaration states, with `Self` standing for the implementor.
    pub const resolveDeclaredTypeSubSelf = lower_protocol.resolveProtoTypeSubSelf;
    pub const typesClearlyDiffer = lower_protocol.typesClearlyDiffer;
    pub const protocolKindOf = lower_protocol.protocolKindOf;
    pub const staticIsAnswer = lower_protocol.staticIsAnswer;
    pub const classifyIsTarget = lower_protocol.classifyIsTarget;
    pub const conformanceTable = lower_protocol.conformanceTable;
    pub const fillConformanceTables = lower_protocol.fillConformanceTables;

    pub const protocolTypeIdWord = lower_protocol.protocolTypeIdWord;
    pub const firstUnimplementedMethod = lower_protocol.firstUnimplementedMethod;
    pub const conformanceAnswer = lower_protocol.conformanceAnswer;
    pub const defaultConstraint = lower_protocol.defaultConstraint;
    pub const isDefaultConstraint = lower_protocol.isDefaultConstraint;
    pub const implementsDefault = lower_protocol.implementsDefault;
    pub const defaultImplMethod = lower_protocol.defaultImplMethod;
    pub const boundNonConformance = lower_protocol.boundNonConformance;
    pub const resolveConcreteTypeName = lower_protocol.resolveConcreteTypeName;
    pub const checkBoundBindings = lower_bound.checkBindings;
    pub const callableBound = lower_bound.callableBound;
    pub const checkCallableBound = lower_bound.checkCallable;
    pub const boundCallableSig = lower_bound.boundCallableSig;
    pub const boundOnBinder = lower_bound.boundOnBinder;
    pub const paramDemand = lower_bound.paramDemand;
    pub const computeHasImpl = lower_protocol.computeHasImpl;

    // --- lower/coerce.zig (lower_coerce) ---
    pub const lowerXX = lower_coerce.lowerXX;
    pub const refuseRvalueInterfaceErasure = lower_coerce.refuseRvalueInterfaceErasure;
    pub const refuseNullAtNonOptional = lower_coerce.refuseNullAtNonOptional;
    pub const tryPackImplMatch = lower_coerce.tryPackImplMatch;
    pub const lowerConvert = lower_coerce.lowerConvert;
    pub const lowerCoerce = lower_coerce.lowerCoerce;
    pub const isLvalueExpr = lower_coerce.isLvalueExpr;
    pub const refStorageAddress = lower_coerce.refStorageAddress;
    pub const arrayToSliceView = lower_coerce.arrayToSliceView;
    pub const refuseArrayLenWord = lower_coerce.refuseArrayLenWord;
    pub const refuseLenWord = lower_coerce.refuseLenWord;
    pub const refuseImplicitLenNarrow = lower_coerce.refuseImplicitLenNarrow;
    pub const foldedInt = lower_coerce.foldedInt;
    pub const isByValueBindingIdent = lower_coerce.isByValueBindingIdent;
    pub const coerceOrErase = lower_coerce.coerceOrErase;
    pub const coerceConstant = lower_coerce.coerceConstant;
    pub const castConstant = lower_coerce.castConstant;
    pub const buildProtocolErasure = lower_coerce.buildProtocolErasure;
    pub const viewOfConcreteAddr = lower_coerce.viewOfConcreteAddr;
    pub const inferConcreteTypeName = lower_coerce.inferConcreteTypeName;
    pub const lowerAnyToF64Dispatch = lower_coerce.lowerAnyToF64Dispatch;
    pub const widenAnyToF64 = lower_coerce.widenAnyToF64;
    pub const boxAnyOf = lower_coerce.boxAnyOf;
    pub const buildDefaultValue = lower_coerce.buildDefaultValue;
    pub const optionalOfFlattened = lower_coerce.optionalOfFlattened;
    pub const zeroValue = lower_coerce.zeroValue;
    pub const nullOf = lower_coerce.nullOf;
    pub const nullAny = lower_coerce.nullAny;
    pub const omittedFieldValue = lower_coerce.omittedFieldValue;
    pub const defaultValue = lower_coerce.defaultValue;
    pub const readsAuthoredDefault = lower_coerce.readsAuthoredDefault;
    pub const refuseDefaultless = lower_coerce.refuseDefaultless;
    pub const refuseOmittedField = lower_coerce.refuseOmittedField;
    pub const refuseDefaultlessPayload = lower_coerce.refuseDefaultlessPayload;
    pub const initDefaultAt = lower_coerce.initDefaultAt;
    pub const initDeclaredDefaultAt = lower_coerce.initDeclaredDefaultAt;
    pub const defaultRunsImpl = lower_coerce.defaultRunsImpl;
    pub const buildRunsImpl = lower_coerce.buildRunsImpl;
    pub const defaultlessHelp = lower_coerce.defaultlessHelp;
    pub const hasDefault = lower_coerce.hasDefault;
    pub const defaultless = lower_coerce.defaultless;
    pub const defaultlessFieldPath = lower_coerce.defaultlessFieldPath;
    pub const lowerCoercedDefault = lower_coerce.lowerCoercedDefault;
    pub const lowerDefaultWithBindings = lower_coerce.lowerDefaultWithBindings;
    pub const memberSubstitution = lower_coerce.memberSubstitution;
    pub const declSignatureType = lower_coerce.declSignatureType;
    pub const functionSignatureType = lower_coerce.functionSignatureType;
    pub const bareFnNameSignature = lower_coerce.bareFnNameSignature;
    pub const coerceToType = lower_coerce.coerceToType;
    pub const coerceExplicit = lower_coerce.coerceExplicit;
    pub const coerceChecked = lower_coerce.coerceChecked;
    pub const checkAssignable = lower_coerce.checkAssignable;
    pub const checkConstantLeaf = lower_coerce.checkConstantLeaf;
    pub const checkConstantWidens = lower_coerce.checkConstantWidens;
    pub const refuseAddedTerminator = lower_coerce.refuseAddedTerminator;
    pub const emitLiteralLocalHelps = lower_coerce.emitLiteralLocalHelps;
    pub const checkFormationWritable = lower_coerce.checkFormationWritable;
    pub const checkReturnable = lower_coerce.checkReturnable;
    pub const conversionAvailable = lower_coerce.conversionAvailable;
    pub const externalErrorsExist = lower_coerce.externalErrorsExist;
    pub const coerceMode = lower_coerce.coerceMode;
    pub const diagNonIntegralNarrow = lower_coerce.diagNonIntegralNarrow;
    pub const foldIntegralFloat = lower_coerce.foldIntegralFloat;
    pub const promoteCVariadicArgs = lower_coerce.promoteCVariadicArgs;
    pub const promotedTailType = lower_coerce.promotedTailType;
    pub const tailAdmissible = lower_coerce.tailAdmissible;
    pub const tailIntegerWidth = lower_coerce.tailIntegerWidth;
    pub const coerceCallArgs = lower_coerce.coerceCallArgs;

    // --- lower/ffi.zig (lower_ffi) ---
    pub const internObjcSelector = lower_ffi.internObjcSelector;
    pub const internObjcClassObject = lower_ffi.internObjcClassObject;
    pub const getSelRegisterNameFid = lower_ffi.getSelRegisterNameFid;
    pub const lowerFfiIntrinsicCall = lower_ffi.lowerFfiIntrinsicCall;
    pub const lowerJniCall = lower_ffi.lowerJniCall;
    pub const lowerRuntimeMethodCall = lower_ffi.lowerRuntimeMethodCall;
    pub const resolveRuntimeClassMemberType = lower_ffi.resolveRuntimeClassMemberType;
    pub const resolveRuntimeMethodReturnType = lower_ffi.resolveRuntimeMethodReturnType;
    pub const runtimeClassStructType = lower_ffi.runtimeClassStructType;
    pub const reserveRuntimeClassType = lower_ffi.reserveRuntimeClassType;
    pub const receiverRuntimeClass = lower_ffi.receiverRuntimeClass;
    pub const lowerObjcMethodCall = lower_ffi.lowerObjcMethodCall;
    pub const lowerObjcStaticCall = lower_ffi.lowerObjcStaticCall;
    pub const lowerRuntimeStaticCall = lower_ffi.lowerRuntimeStaticCall;
    pub const lowerSuperCall = lower_ffi.lowerSuperCall;
    pub const superMethod = lower_ffi.superMethod;
    pub const registerRuntimeClassDecl = lower_ffi.registerRuntimeClassDecl;
    pub const resolveObjcParentName = lower_ffi.resolveObjcParentName;
    pub const declareObjcDefinedStateIvarGlobal = lower_ffi.declareObjcDefinedStateIvarGlobal;
    pub const declareObjcDefinedClassGlobal = lower_ffi.declareObjcDefinedClassGlobal;
    pub const registerObjcDefinedClassMethods = lower_ffi.registerObjcDefinedClassMethods;
    pub const synthesizeFnDeclFromObjcMethod = lower_ffi.synthesizeFnDeclFromObjcMethod;
    pub const lookupObjcDefinedClassForMethod = lower_ffi.lookupObjcDefinedClassForMethod;
    pub const getJniEnvTlFids = lower_ffi.getJniEnvTlFids;
    pub const registerNamespacedRuntimeClasses = lower_ffi.registerNamespacedRuntimeClasses;
    pub const synthesizeJniClassStubs = lower_ffi.synthesizeJniClassStubs;
    pub const synthesizeJniClassStub = lower_ffi.synthesizeJniClassStub;

    // --- lower/objc_class.zig (lower_objc_class) ---
    pub const lowerObjcDefinedClassMethods = lower_objc_class.lowerObjcDefinedClassMethods;
    pub const lookupObjcPropertyOnPointer = lower_objc_class.lookupObjcPropertyOnPointer;
    pub const findRuntimeMethodInChain = lower_objc_class.findRuntimeMethodInChain;
    pub const findRuntimeClassMethod = lower_objc_class.findRuntimeClassMethod;
    pub const findRuntimePropertyInChain = lower_objc_class.findRuntimePropertyInChain;
    pub const lookupObjcDefinedStateFieldOnPointer = lower_objc_class.lookupObjcDefinedStateFieldOnPointer;
    pub const lowerObjcDefinedStateFieldRead = lower_objc_class.lowerObjcDefinedStateFieldRead;
    pub const lowerObjcDefinedStateForObj = lower_objc_class.lowerObjcDefinedStateForObj;
    pub const lowerObjcPropertyGetter = lower_objc_class.lowerObjcPropertyGetter;
    pub const lowerObjcPropertySetter = lower_objc_class.lowerObjcPropertySetter;
    pub const ensureCRuntimeDecl = lower_objc_class.ensureCRuntimeDecl;
    pub const ensureArcRuntimeDecls = lower_objc_class.ensureArcRuntimeDecls;
    pub const emitObjcDefinedClassImps = lower_objc_class.emitObjcDefinedClassImps;
    pub const emitObjcDefinedClassPropertyImps = lower_objc_class.emitObjcDefinedClassPropertyImps;
    pub const emitObjcDefinedPropertyGetter = lower_objc_class.emitObjcDefinedPropertyGetter;
    pub const emitObjcDefinedPropertySetter = lower_objc_class.emitObjcDefinedPropertySetter;
    pub const registerObjcDefinedPropertyMethodEntries = lower_objc_class.registerObjcDefinedPropertyMethodEntries;
    pub const emitObjcDefinedClassImp = lower_objc_class.emitObjcDefinedClassImp;
    pub const emitObjcDefinedClassAllocImp = lower_objc_class.emitObjcDefinedClassAllocImp;
    pub const emitObjcDefinedAllocAndInit = lower_objc_class.emitObjcDefinedAllocAndInit;
    pub const emitObjcDefinedClassStaticImp = lower_objc_class.emitObjcDefinedClassStaticImp;
    pub const emitObjcDefinedClassDeallocImp = lower_objc_class.emitObjcDefinedClassDeallocImp;
    pub const internStringConstantGlobal = lower_objc_class.internStringConstantGlobal;
    pub const lookupGlobalIdByName = lower_objc_class.lookupGlobalIdByName;

    // --- lower/call.zig (lower_call) ---
    pub const CaptureInfo = lower_closure.CaptureInfo;
    pub const lowerCall = lower_call.lowerCall;
    pub const ufcsGenericBindsAll = lower_call.ufcsGenericBindsAll;
    pub const ufcsReceiverConcrete = lower_call.ufcsReceiverConcrete;
    pub const ufcsFunction = lower_call.ufcsFunction;
    pub const selectUfcsGenericByReceiver = lower_call.selectUfcsGenericByReceiver;
    pub const diagnoseMissingContext = lower_call.diagnoseMissingContext;
    pub const prependCtxIfNeeded = lower_call.prependCtxIfNeeded;
    pub const resolveFuncByName = lower_call.resolveFuncByName;
    pub const reportHiddenFunction = lower_call.reportHiddenFunction;
    pub const resolveBuiltin = lower_call.resolveBuiltin;
    pub const lowerGenericCall = lower_call.lowerGenericCall;
    pub const tryLowerReflectionCall = lower_call.tryLowerReflectionCall;
    pub const tryLowerAtomicIntrinsic = lower_call.tryLowerAtomicIntrinsic;
    pub const tryLowerVolatileIntrinsic = lower_call.tryLowerVolatileIntrinsic;
    pub const tryLowerBitIntrinsic = lower_call.tryLowerBitIntrinsic;
    pub const tryLowerSimdIntrinsic = lower_call.tryLowerSimdIntrinsic;
    pub const tryLowerMathIntrinsic = lower_call.tryLowerMathIntrinsic;
    pub const bitMaskType = lower_call.bitMaskType;
    pub const vectorElemType = lower_call.vectorElemType;
    pub const runtimeBinding = lower_binding.runtimeBinding;
    pub const traceFrameType = lower_binding.traceFrameType;
    pub const isMetaMember = lower_binding.isMetaMember;
    pub const ownerAuthored = lower_binding.ownerAuthored;
    pub const reflectionArgIsType = lower_call.reflectionArgIsType;
    pub const reflectionTypeArgGuard = lower_call.reflectionTypeArgGuard;
    pub const reflectionErrorSentinel = lower_call.reflectionErrorSentinel;
    pub const persistArity = lower_call.persistArity;
    pub const persistEnvType = lower_call.persistEnvType;
    pub const appendDefaultArgs = lower_call.appendDefaultArgs;
    pub const lowerDefaultArg = lower_call.lowerDefaultArg;
    pub const localArgAddress = lower_call.localArgAddress;
    pub const checkCallArity = lower_call.checkCallArity;
    pub const expandCallDefaults = lower_call.expandCallDefaults;
    pub const userParamTypes = lower_call.userParamTypes;
    pub const resolveCallParamTypes = lower_call.resolveCallParamTypes;
    pub const writtenParamTypes = lower_call.writtenParamTypes;
    pub const writtenCallee = lower_call.writtenCallee;
    pub const callableLocalShadow = lower_call.callableLocalShadow;

    // --- lower/cvariadic.zig (lower_cvariadic) ---
    pub const tryLowerCursorIntrinsic = lower_cvariadic.tryLowerIntrinsic;
    pub const refuseCursorValue = lower_cvariadic.refuseValue;
    pub const refuseCursorEscape = lower_cvariadic.refuseEscape;
    pub const refuseCursorInspection = lower_cvariadic.refuseInspection;
    pub const refuseCursorCapture = lower_cvariadic.refuseCapture;
    pub const refuseCursorMember = lower_cvariadic.refuseMember;
    pub const mentionsCursorType = lower_cvariadic.mentionsCursorType;
    pub const refuseCursorParam = lower_cvariadic.refuseParam;
    pub const refuseCursorSignature = lower_cvariadic.refuseSignature;
    pub const bindBoundaryCursorParam = lower_cvariadic.bindBoundaryParam;
    pub const boundaryCursorArg = lower_cvariadic.boundaryArg;
    pub const cursorStorageFields = lower_cvariadic.storageFields;
    pub const cursorTemplatePreflight = lower_cvariadic.templatePreflight;
    pub const cursorProtocolTemplatePreflight = lower_cvariadic.protocolTemplatePreflight;
    pub const refuseCursorMethodParam = lower_cvariadic.refuseMethodParam;

    // --- lower/pack.zig (lower_pack) ---
    pub const lowerPackElems = lower_pack.lowerPackElems;
    pub const lowerPackValueProjection = lower_pack.lowerPackValueProjection;
    pub const packSpreadRefs = lower_pack.packSpreadRefs;
    pub const valueSpreadRefs = lower_pack.valueSpreadRefs;
    pub const materializePackTuple = lower_pack.materializePackTuple;
    pub const expandSpreadArgNodes = lower_pack.expandSpreadArgNodes;
    pub const diagPackIndexOOB = lower_pack.diagPackIndexOOB;
    pub const packArgNodeAt = lower_pack.packArgNodeAt;
    pub const comptimeIndexOf = lower_pack.comptimeIndexOf;
    pub const diagPackAsValue = lower_pack.diagPackAsValue;
    pub const isPackName = lower_pack.isPackName;
    pub const lowerPackToSlice = lower_pack.lowerPackToSlice;
    pub const lowerVariadicArgs = lower_pack.lowerVariadicArgs;
    pub const packVariadicCallArgs = lower_pack.packVariadicCallArgs;
    pub const buildPackSliceValue = lower_pack.buildPackSliceValue;
    pub const materialisePackSlice = lower_pack.materialisePackSlice;
    pub const lowerPackFnCall = lower_pack.lowerPackFnCall;
    pub const lowerPackFnCallNamed = lower_pack.lowerPackFnCallNamed;
    pub const monomorphizePackFn = lower_pack.monomorphizePackFn;
    pub const resolvePackProjection = lower_pack.resolvePackProjection;
    pub const isPackFn = lower_pack.isPackFn;
    pub const isPackParam = lower_pack.isPackParam;

    // --- lower/generic.zig (lower_generic) ---
    pub const instanceName = lower_generic.instanceName;
    pub const monomorphizeFunction = lower_generic.monomorphizeFunction;
    pub const genericLiteralType = lower_expr.genericLiteralType;
    pub const instantiateGenericStruct = lower_generic.instantiateGenericStruct;
    pub const instantiateGenericStructBound = lower_generic.instantiateGenericStructBound;
    pub const mangledInstanceName = lower_generic.mangledInstanceName;
    pub const instantiateTypeFunction = lower_generic.instantiateTypeFunction;
    pub const instantiateTypeUnion = lower_generic.instantiateTypeUnion;
    pub const findStructInBody = lower_generic.findStructInBody;
    pub const findUnionInBody = lower_generic.findUnionInBody;
    pub const findReturnTypeExpr = lower_generic.findReturnTypeExpr;
    pub const returnExprMintsType = lower_generic.returnExprMintsType;
    pub const genericInstanceMethod = lower_generic.genericInstanceMethod;
    pub const genericInstanceMethodReturnType = lower_generic.genericInstanceMethodReturnType;
    pub const genericStaticHeadMethod = lower_generic.genericStaticHeadMethod;
    pub const ensureGenericInstanceMethodLowered = lower_generic.ensureGenericInstanceMethodLowered;
    pub const lowerComptimeGenericInstanceMethod = lower_generic.lowerComptimeGenericInstanceMethod;
    pub const assertInstanceMapsCoincide = lower_generic.assertInstanceMapsCoincide;
    pub const isStaticTypeArg = lower_generic.isStaticTypeArg;
    pub const isTypeReturningCallNode = lower_generic.isTypeReturningCallNode;
    pub const isGenericTypeConstructorCallNode = lower_generic.isGenericTypeConstructorCallNode;
    pub const isGenericTypeConstructorHead = lower_generic.isGenericTypeConstructorHead;
    pub const isStaticTypeRef = lower_generic.isStaticTypeRef;
    pub const probeFormedType = lower_generic.probeFormedType;
    pub const resolveTupleLiteralTypeArg = lower_generic.resolveTupleLiteralTypeArg;
    pub const resolveTypeArg = lower_generic.resolveTypeArg;
    pub const resolveTypeInfoMemberType = lower_generic.resolveTypeInfoMemberType;
    pub const resolveTypeInfoFields = lower_generic.resolveTypeInfoFields;
    pub const refuseTypeInfoProjection = lower_generic.refuseTypeInfoProjection;
    pub const qualifiedNominalTypeArg = lower_generic.qualifiedNominalTypeArg;
    pub const formatTypeName = lower_generic.formatTypeName;
    pub const matchTypeParam = lower_generic.matchTypeParam;
    pub const matchTypeParamStatic = lower_generic.matchTypeParamStatic;
    pub const extractTypeParam = lower_generic.extractTypeParam;
    pub const mangleTypeName = lower_generic.mangleTypeName;
    pub const resolveTypeCategoryTags = lower_generic.resolveTypeCategoryTags;
    pub const inferMatchResultType = lower_generic.inferMatchResultType;
    pub const matchCaptureType = lower_generic.matchCaptureType;
    pub const unifyValueArmTypes = lower_generic.unifyValueArmTypes;
    pub const meetValueArms = lower_generic.meetValueArms;
    pub const isTypeCategoryMatch = lower_generic.isTypeCategoryMatch;
    pub const isRuntimeCategoryName = lower_generic.isRuntimeCategoryName;
    pub const isTypeParamDecl = lower_generic.isTypeParamDecl;
    pub const hasComptimeParams = lower_generic.hasComptimeParams;
    pub const isPlainFreeFn = lower_generic.isPlainFreeFn;
    pub const selectGenericStructHead = lower_generic.selectGenericStructHead;
    pub const selectGenericStructCallee = lower_generic.selectGenericStructCallee;
    pub const headTypeLeak = lower_generic.headTypeLeak;
    pub const headNameOfCallee = lower_generic.headNameOfCallee;
    pub const headTypeGate = lower_generic.headTypeGate;
    pub const selectHeadType = lower_generic.selectHeadType;
    pub const headFnLeak = lower_generic.headFnLeak;
    pub const flatFnAuthorAmbiguous = lower_generic.flatFnAuthorAmbiguous;
    pub const flatFnAuthorVisible = lower_generic.flatFnAuthorVisible;
    pub const visibleTypeFnHead = lower_generic.visibleTypeFnHead;
    pub const resolveTypeCallWithBindings = lower_generic.resolveTypeCallWithBindings;
    pub const resolveParameterizedWithBindings = lower_generic.resolveParameterizedWithBindings;
    pub const resolveValueParamArg = lower_generic.resolveValueParamArg;
    pub const canonicalIntConstraintName = lower_generic.canonicalIntConstraintName;
    pub const diagValueParamNotConst = lower_generic.diagValueParamNotConst;
    pub const diagValueParamRange = lower_generic.diagValueParamRange;

    // --- lower/expr.zig (lower_expr) ---
    pub const lowerStructLiteral = lower_expr.lowerStructLiteral;
    pub const refuseEmptyLiteral = lower_expr.refuseEmptyLiteral;
    pub const refuseSliceCollapsingValue = lower_expr.refuseSliceCollapsingValue;
    pub const payloadEnumHead = lower_expr.payloadEnumHead;
    pub const StructLiteralIndices = lower_expr.StructLiteralIndices;
    pub const literalSpreadTypes = lower_expr.literalSpreadTypes;
    pub const checkPlainInitializerNames = lower_expr.checkPlainInitializerNames;
    pub const refuseVoidElement = lower_expr.refuseVoidElement;
    pub const inferAnonStructType = lower_expr.inferAnonStructType;
    pub const synthesizeAnonStruct = lower_expr.synthesizeAnonStruct;
    pub const lowerInitBlock = lower_expr.lowerInitBlock;
    pub const lowerSelfBlock = lower_expr.lowerSelfBlock;
    pub const getStructFields = lower_expr.getStructFields;
    pub const structDeclaringSource = lower_expr.structDeclaringSource;
    pub const privateFieldHere = lower_expr.privateFieldHere;
    pub const diagPrivateField = lower_expr.diagPrivateField;
    pub const FieldLookup = lower_expr.FieldLookup;
    pub const lookupField = lower_expr.lookupField;
    pub const payloadPromotes = lower_expr.payloadPromotes;
    pub const mentionField = lower_expr.mentionField;
    pub const getAccessorFor = lower_expr.getAccessorFor;
    pub const getSetterFor = lower_expr.getSetterFor;
    pub const getterReturnTypeOnDeref = lower_expr.getterReturnTypeOnDeref;
    pub const fixupMethodReceiver = lower_expr.fixupMethodReceiver;
    pub const getStructTypeName = lower_expr.getStructTypeName;
    pub const builtinTypeName = lower_expr.builtinTypeName;
    pub const resolveFieldType = lower_expr.resolveFieldType;
    pub const lowerFieldAccess = lower_expr.lowerFieldAccess;
    pub const fieldReadRoot = lower_expr.fieldReadRoot;
    pub const fieldReadAddress = lower_expr.fieldReadAddress;
    pub const identifierBindsValue = lower_expr.identifierBindsValue;
    pub const limitReceiverType = lower_expr.limitReceiverType;
    pub const lowerNumericLimit = lower_expr.lowerNumericLimit;
    pub const typeLimitInt = lower_expr.typeLimitInt;
    pub const lowerStructConstant = lower_expr.lowerStructConstant;
    pub const lowerStringLiteral = lower_expr.lowerStringLiteral;
    pub const stringLiteralBytes = lower_expr.stringLiteralBytes;
    pub const typeNamedHere = lower_expr.typeNamedHere;
    pub const literalShape = lower_expr.literalShape;
    pub const literalType = lower_expr.literalType;
    pub const literalNodeType = lower_expr.literalNodeType;
    pub const stringLiteralFits = lower_expr.stringLiteralFits;
    pub const lowerOptionalChain = lower_expr.lowerOptionalChain;
    pub const lowerOptionalChainIndex = lower_expr.lowerOptionalChainIndex;
    pub const vectorLaneIndex = lower_expr.vectorLaneIndex;
    pub const parseSwizzle = lower_expr.parseSwizzle;
    pub const swizzleRecvOf = lower_expr.swizzleRecvOf;
    pub const swizzleStaticLen = lower_expr.swizzleStaticLen;
    pub const swizzleResultType = lower_expr.swizzleResultType;
    pub const diagnoseSwizzleParse = lower_expr.diagnoseSwizzleParse;
    pub const diagnoseSwizzleOob = lower_expr.diagnoseSwizzleOob;
    pub const lowerSwizzleRead = lower_expr.lowerSwizzleRead;
    pub const lowerFieldAccessOnType = lower_expr.lowerFieldAccessOnType;
    pub const errorViewFieldType = lower_expr.errorViewFieldType;
    pub const lowerEnumLiteral = lower_expr.lowerEnumLiteral;
    pub const lowerErrorMemberShorthand = lower_expr.lowerErrorMemberShorthand;
    pub const anonymousErrorMember = lower_expr.anonymousErrorMember;
    pub const lowerQualifiedErrorMember = lower_expr.lowerQualifiedErrorMember;
    pub const lowerTaggedEnumLiteral = lower_expr.lowerTaggedEnumLiteral;
    pub const findTaggedVariant = lower_expr.findTaggedVariant;
    pub const variantDefault = lower_expr.variantDefault;
    pub const emitBadVariant = lower_expr.emitBadVariant;
    pub const emitBadEnumVariant = lower_expr.emitBadEnumVariant;
    pub const bracedVariant = lower_expr.bracedVariant;
    pub const refuseExtraPayloadValues = lower_expr.refuseExtraPayloadValues;
    pub const isPayloadlessVariant = lower_expr.isPayloadlessVariant;
    pub const isElseMember = lower_expr.isElseMember;
    pub const elseMemberCall = lower_expr.elseMemberCall;
    pub const refuseBareElseMember = lower_expr.refuseBareElseMember;
    pub const refuseBarePayloadVariant = lower_expr.refuseBarePayloadVariant;
    pub const dedupeExternSymbol = lower_decl.dedupeExternSymbol;
    pub const resolveVariantValue = lower_expr.resolveVariantValue;
    pub const resolveVariantIndex = lower_expr.resolveVariantIndex;
    pub const hasVariant = lower_expr.hasVariant;
    pub const qualifiedVariantEnum = lower_expr.qualifiedVariantEnum;
    pub const lowerArrayLiteral = lower_expr.lowerArrayLiteral;
    pub const arrayLiteralType = lower_expr.arrayLiteralType;
    pub const builtArrayLiteralType = lower_expr.builtArrayLiteralType;
    pub const resolveArrayLiteralType = lower_expr.resolveArrayLiteralType;
    pub const resolveDeclTypeAnnotation = lower_expr.resolveDeclTypeAnnotation;
    pub const resolveDeclTypeAnnotationQuiet = lower_expr.resolveDeclTypeAnnotationQuiet;
    pub const resolveInferredArrayFromStructLiteral = lower_expr.resolveInferredArrayFromStructLiteral;
    pub const expandedElementCount = lower_expr.expandedElementCount;
    pub const expandedFieldInitCount = lower_expr.expandedFieldInitCount;
    pub const lowerIndexExpr = lower_expr.lowerIndexExpr;
    pub const lowerIndexOperand = lower_expr.lowerIndexOperand;
    pub const indexLoweredValue = lower_expr.indexLoweredValue;
    pub const diagNonIndexable = lower_expr.diagNonIndexable;
    pub const lowerSliceExpr = lower_expr.lowerSliceExpr;
    pub const lowerTupleLiteral = lower_expr.lowerTupleLiteral;
    pub const lowerDerefExpr = lower_expr.lowerDerefExpr;
    pub const derefPointee = lower_expr.derefPointee;
    pub const diagProvenUnwrap = lower_expr.diagProvenUnwrap;
    pub const lowerForceUnwrap = lower_expr.lowerForceUnwrap;
    pub const forceUnwrapPlace = lower_expr.forceUnwrapPlace;
    pub const diagOptionalOperand = lower_expr.diagOptionalOperand;
    pub const unwrapOptionalOperand = lower_expr.unwrapOptionalOperand;
    pub const lowerNullCoalesce = lower_expr.lowerNullCoalesce;
    pub const lowerCastOperand = lower_expr.lowerCastOperand;
    pub const resolveOptionalInner = lower_expr.resolveOptionalInner;
    pub const lowerExpr = lower_expr.lowerExpr;
    pub const lowerMarkedExpr = lower_expr.lowerMarkedExpr;
    pub const lowerAsmExpr = lower_expr.lowerAsmExpr;
    pub const asmResultType = lower_expr.asmResultType;
    pub const refCapturePointee = lower_expr.refCapturePointee;
    pub const lowerBinaryOp = lower_expr.lowerBinaryOp;
    pub const meetArithOperands = lower_expr.meetArithOperands;
    pub const lowerIs = lower_expr.lowerIs;
    pub const conformanceAsk = lower_expr.conformanceAsk;
    pub const lowerBoolCondition = lower_expr.lowerBoolCondition;
    pub const checkConditionType = lower_expr.checkConditionType;
    pub const lowerFieldEquality = lower_expr.lowerFieldEquality;
    pub const lowerOptionalEquality = lower_expr.lowerOptionalEquality;
    pub const lowerOptionalMixedEquality = lower_expr.lowerOptionalMixedEquality;
    pub const lowerChainedComparison = lower_expr.lowerChainedComparison;

    // --- lower/closure.zig (lower_closure) ---
    pub const lowerLambda = lower_closure.lowerLambda;
    pub const createBareFnTrampoline = lower_closure.createBareFnTrampoline;
    pub const fnPointerThunk = lower_closure.fnPointerThunk;
    pub const fnPromotesTo = lower_closure.fnPromotesTo;
    pub const createClosureToBareFnAdapter = lower_closure.createClosureToBareFnAdapter;
    pub const collectCaptures = lower_closure.collectCaptures;
    pub const uniqueLambdaOf = lower_closure.uniqueLambdaOf;
    pub const lambdaEnvType = lower_closure.lambdaEnvType;
    pub const uniqueLambdaThrough = lower_closure.uniqueLambdaThrough;
    pub const callableSigOf = lower_closure.callableSigOf;
    pub const callableShapeOf = lower_closure.callableShapeOf;
    pub const fnTypeThrough = lower_closure.fnTypeThrough;
    pub const callableNominalThrough = lower_closure.callableNominalThrough;

    // --- lower/init_plan.zig (`@Init(T)`) ---
    pub const initTargetOf = lower_init_plan.initTargetOf;
    pub const initBinderType = lower_init_plan.binderType;
    pub const formInitPlan = lower_init_plan.formInitPlan;
    pub const formationWriteValue = lower_init_plan.formationWriteValue;
    pub const lowerInitWrite = lower_init_plan.lowerInitWrite;
    pub const lowerInitSite = lower_init_plan.lowerInitSite;

    // --- lower/build_block.zig (`@BuildBlock(P)`) ---
    // --- lower/open_set.zig (`@OpenSet` / `@OpenVariant`) ---
    pub const memberAuthor = lower_open_set.memberAuthor;
    pub const registerOpenSetDecl = lower_open_set.registerSetDecl;
    pub const admitOpenVariant = lower_open_set.admitVariant;
    pub const openSetOf = lower_open_set.setOf;
    pub const isOpenSet = lower_open_set.isOpenSet;
    pub const openSetDeclNamed = lower_open_set.setDeclNamed;
    pub const openSetRequiredMethod = lower_open_set.requiredMethod;
    pub const openSetMethodReturnType = lower_open_set.methodReturnType;
    pub const openSetDeclVerdict = lower_open_set.setDeclVerdict;
    pub const bareTypeVerdict = lower_open_set.bareTypeVerdict;
    pub const noteOpenSetGenericMember = lower_open_set.noteGenericMember;
    pub const reportUnreachedGenericHeads = lower_open_set.reportUnreachedGenericHeads;
    pub const openSetLayoutDependsOnSet = lower_open_set.layoutDependsOnSet;
    pub const openSetLayoutFinal = lower_open_set.layoutFinal;
    pub const freezeOpenSets = lower_open_set.freezeSets;
    pub const convergeOpenSets = lower_open_set.converge;
    pub const factScheduler = lower_open_set.factScheduler;
    pub const refuseUnfrozenLayout = lower_open_set.refuseUnfrozenLayout;
    pub const openSetDeclaresMembership = lower_open_set.declaresMembership;
    pub const openSetOfMember = lower_open_set.setOfMember;
    pub const refuseOpenSetNonMember = lower_open_set.refuseNonMember;
    pub const refuseSetFromAny = lower_open_set.refuseSetFromAny;
    pub const refuseOpenSetNonMemberTarget = lower_open_set.refuseNonMemberTarget;
    pub const refuseOpenSetArm = lower_open_set.refuseSetArm;
    pub const noteOpenSetInstantiation = lower_open_set.noteInstantiation;
    pub const openSetMembershipHelp = lower_open_set.membershipHelp;
    pub const refuseUntemperedDowncast = lower_open_set.refuseUntemperedDowncast;
    pub const coerceMemberToSet = lower_open_set.coerceMemberToSet;
    pub const openSetSlotAddress = lower_open_set.slotAddress;
    pub const openSetMemberTypeId = lower_open_set.memberTypeId;
    pub const openSetAnyView = lower_open_set.anyView;
    pub const emitOpenSetDispatch = lower_open_set.emitDispatch;
    pub const materializeOpenSetArms = lower_open_set.materializeArms;

    pub const blockProtocolOf = lower_build_block.blockProtocolOf;
    pub const blockBinderType = lower_build_block.binderType;
    pub const formBuildBlock = lower_build_block.formBlock;
    pub const lowerBuildBlockRun = lower_build_block.lowerRun;
    pub const lowerBuildBlockShape = lower_build_block.lowerShape;
    pub const lowerBuildBlockSite = lower_build_block.lowerSite;
    pub const interceptBuildExpression = lower_build_block.interceptExpression;
    pub const rejectBlockBinding = lower_build_block.rejectBinding;
    pub const rejectBlockCapture = lower_build_block.rejectCapture;
    pub const rejectBlockReturn = lower_build_block.rejectReturn;
    pub const appendIntField = lower_build_block.appendIntField;
};
