const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("../errors.zig");
const types = @import("types.zig");
const inst = @import("inst.zig");
const module_mod = @import("module.zig");
const comptime_value = @import("comptime_value.zig");
const comptime_vm = @import("comptime_vm.zig");

const TypeId = types.TypeId;
const TypeTable = types.TypeTable;
const FuncId = inst.FuncId;
const Module = module_mod.Module;
const Value = comptime_value.Value;

pub const SourceContext = struct {
    import_sources: ?*const std.StringHashMap([:0]const u8) = null,
    main_file: []const u8 = "",

    pub fn sourceForFile(self: SourceContext, file: []const u8) []const u8 {
        const is = self.import_sources orelse return "";
        if (is.get(file)) |s| return s;
        if (self.main_file.len > 0) {
            if (is.get(self.main_file)) |s| return s;
        }
        return "";
    }
};

pub fn comptimeErrChannel(tt: *const TypeTable, ty: TypeId) ?TypeId {
    if (ty.isBuiltin()) return null;
    return switch (tt.get(ty)) {
        .@"error" => ty,
        .failable => |f| f.err,
        else => null,
    };
}

pub fn escapedMember(channel: Value) u32 {
    return switch (channel) {
        .int => |v| @truncate(@as(u64, @bitCast(v))),
        .aggregate => |parts| if (parts.len > 0) escapedMember(parts[0]) else 0,
        else => 0,
    };
}

pub fn reportComptimeEscape(
    mod: *const Module,
    src_ctx: SourceContext,
    evaluation: *const comptime_vm.Evaluation,
    label: []const u8,
    tag: u32,
) void {
    const tname = mod.types.tags.getName(tag);
    std.debug.print("error: comptime `@run` ({s}) raised an unhandled error: {s}\n", .{ label, tname });
    const n = evaluation.traceLen();
    if (n > 0) {
        std.debug.print("error return trace (most recent call last):\n", .{});
        if (evaluation.traceTruncated()) {
            std.debug.print("  ... older frames omitted (buffer full)\n", .{});
        }
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const packed_frame = evaluation.traceFrameAt(i) orelse continue;
            const fid: u32 = @intCast(packed_frame >> 32);
            const offset: u32 = @truncate(packed_frame);
            if (fid >= mod.functions.items.len) continue;
            const func = mod.getFunction(FuncId.fromIndex(fid));
            const fname = mod.types.getString(func.name);
            const file_full = func.source_file orelse "";
            const file = std.fs.path.basename(file_full);
            var line: usize = 1;
            var col: usize = 1;
            if (src_ctx.import_sources) |sm| {
                if (sm.get(file_full)) |src| {
                    const loc = errors.SourceLoc.compute(src, offset);
                    line = loc.line;
                    col = loc.col;
                }
            }
            std.debug.print("  {s} at {s}:{d}:{d}\n", .{ fname, file, line, col });
        }
    }
    std.debug.print("help: handle it at the `@run` site — `@run <expr> catch |e| {{ ... }}`\n", .{});
}

pub fn reportComptimeFailure(
    alloc: Allocator,
    src_ctx: SourceContext,
    evaluation: *const comptime_vm.Evaluation,
    comptime fmt: []const u8,
    args: anytype,
) void {
    const fault = evaluation.vm.fault_loc orelse {
        std.debug.print("error: " ++ fmt ++ "\n", args);
        return;
    };
    const file = fault.source_file orelse src_ctx.main_file;
    var diagnostics = errors.DiagnosticList.init(alloc, src_ctx.sourceForFile(file), file);
    defer diagnostics.deinit();
    const message = std.fmt.allocPrint(alloc, fmt, args) catch unreachable;
    defer alloc.free(message);
    diagnostics.add(.err, message, .{ .start = fault.span.start, .end = fault.span.end });
    diagnostics.renderStderr();
}

pub fn checkComptimeFailable(
    mod: *const Module,
    src_ctx: SourceContext,
    evaluation: *const comptime_vm.Evaluation,
    result: Value,
    fail_ty: TypeId,
    label: []const u8,
) ?Value {
    const channel = comptimeErrChannel(&mod.types, fail_ty) orelse return result;
    var tag: u32 = 0;
    var success: Value = .void_val;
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
    reportComptimeEscape(mod, src_ctx, evaluation, label, tag);
    return null;
}

pub fn readHostBytes(addr: usize, len: usize) ?[]const u8 {
    if (addr == 0) return if (len == 0) &.{} else null;
    const ptr: [*]const u8 = @ptrFromInt(addr);
    return ptr[0..len];
}

pub fn sliceFatPointerType(tt: *const TypeTable, ty: TypeId) ?TypeId {
    const cty = tt.canonicalType(ty);
    return switch (tt.get(cty)) {
        .slice => cty,
        .optional => |o| if (tt.optionalShape(o.child) == .slice) tt.canonicalType(o.child) else null,
        else => null,
    };
}

pub const SliceLift = union(enum) {
    image_ref: struct {
        ref: Value.ImageRef,
        len: usize,
    },
    bytes: []const u8,
};

pub fn liftSliceAggregate(fields: []const Value, global_name: []const u8) ?SliceLift {
    if (fields.len != 2) return null;
    const data = fields[0];
    const len_i = fields[1].asInt() orelse {
        std.debug.print(
            "error: comptime init of '{s}' produced a slice whose length is not an integer\n",
            .{global_name},
        );
        return null;
    };
    const len = std.math.cast(usize, len_i) orelse {
        std.debug.print(
            "error: comptime init of '{s}' produced a slice with negative length {d}\n",
            .{ global_name, len_i },
        );
        return null;
    };
    if (data == .image_ref) {
        return .{ .image_ref = .{ .ref = data.image_ref, .len = len } };
    }
    const bytes_opt: ?[]const u8 = switch (data) {
        .byte_ptr => |addr| readHostBytes(addr, len),
        .int => |iv| if (iv == 0 and len == 0) &.{} else if (iv == 0) null else readHostBytes(@as(usize, @bitCast(iv)), len),
        .string => |s| if (len <= s.len) s[0..len] else null,
        else => null,
    };
    const bytes = bytes_opt orelse {
        std.debug.print(
            "error: comptime init of '{s}' produced a slice whose data ({s}) cannot resolve to {d} bytes\n",
            .{ global_name, @tagName(data), len },
        );
        return null;
    };
    return .{ .bytes = bytes };
}

pub fn formatObjectGlobalName(alloc: Allocator, index: usize) Allocator.Error![:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, "__sx_ct_obj.{d}", .{index}, 0);
}

/// Memoizes anonymous image globals for escaped comptime temporaries.
/// The placeholder enters the map before `initialize` runs so cyclic
/// referents resolve to the same handle.
pub fn ObjectTable(comptime Handle: type) type {
    return struct {
        const Self = @This();
        map: std.AutoHashMap(usize, Handle),
        next_index: usize = 0,

        pub fn init(alloc: Allocator) Self {
            return .{ .map = std.AutoHashMap(usize, Handle).init(alloc) };
        }

        pub fn deinit(self: *Self) void {
            self.map.deinit();
        }

        pub fn getOrIntern(
            self: *Self,
            alloc: Allocator,
            obj: *const Value.ImageObject,
            ctx: anytype,
            comptime createPlaceholder: fn (@TypeOf(ctx), [:0]const u8, TypeId) anyerror!Handle,
            comptime initialize: fn (@TypeOf(ctx), Handle, *const Value.ImageObject) anyerror!Handle,
        ) anyerror!Handle {
            const key = @intFromPtr(obj);
            if (self.map.get(key)) |existing| return existing;
            const index = self.next_index;
            self.next_index += 1;
            const name = try formatObjectGlobalName(alloc, index);
            defer alloc.free(name);
            const placeholder = try createPlaceholder(ctx, name, obj.ty);
            try self.map.put(key, placeholder);
            const finalized = try initialize(ctx, placeholder, obj);
            try self.map.put(key, finalized);
            return finalized;
        }
    };
}

test "object global names allocate without fixed-buffer truncation" {
    const n0 = try formatObjectGlobalName(std.testing.allocator, 0);
    defer std.testing.allocator.free(n0);
    try std.testing.expectEqualStrings("__sx_ct_obj.0", n0);

    const n_big = try formatObjectGlobalName(std.testing.allocator, 123456789);
    defer std.testing.allocator.free(n_big);
    try std.testing.expectEqualStrings("__sx_ct_obj.123456789", n_big);
}

test "object table reuses handle on cyclic self-reference" {
    const State = struct {
        table: ObjectTable(u32),
        created: usize = 0,
        names: std.ArrayList([]u8) = .empty,

        fn placeholder(self: *@This(), name: [:0]const u8, _: TypeId) anyerror!u32 {
            try self.names.append(std.testing.allocator, try std.testing.allocator.dupe(u8, name));
            const id: u32 = @intCast(self.created);
            self.created += 1;
            return id;
        }

        fn initialize(self: *@This(), handle: u32, obj: *const Value.ImageObject) anyerror!u32 {
            if (obj.value == .image_ref) {
                const again = try self.table.getOrIntern(std.testing.allocator, obj.value.image_ref.object, self, placeholder, initialize);
                try std.testing.expectEqual(handle, again);
            }
            return handle;
        }
    };

    var st = State{ .table = ObjectTable(u32).init(std.testing.allocator) };
    defer {
        for (st.names.items) |s| std.testing.allocator.free(s);
        st.names.deinit(std.testing.allocator);
        st.table.deinit();
    }

    var obj = Value.ImageObject{ .ty = .i64, .value = .undef };
    obj.value = .{ .image_ref = .{ .object = &obj } };

    const h = try st.table.getOrIntern(std.testing.allocator, &obj, &st, State.placeholder, State.initialize);
    try std.testing.expectEqual(@as(u32, 0), h);
    try std.testing.expectEqual(@as(usize, 1), st.created);
    try std.testing.expectEqualStrings("__sx_ct_obj.0", st.names.items[0]);
}

test "escapedMember reads scalar and payload-carrying channels" {
    try std.testing.expectEqual(@as(u32, 7), escapedMember(.{ .int = 7 }));
    const parts = [_]Value{ .{ .int = 9 }, .{ .int = 42 } };
    try std.testing.expectEqual(@as(u32, 9), escapedMember(.{ .aggregate = &parts }));
    try std.testing.expectEqual(@as(u32, 0), escapedMember(.{ .aggregate = &.{} }));
}

test "readHostBytes allows empty slice at null and rejects non-empty null" {
    const empty = readHostBytes(0, 0) orelse unreachable;
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expect(readHostBytes(0, 4) == null);
    const data = "abcd";
    const got = readHostBytes(@intFromPtr(data.ptr), 3) orelse unreachable;
    try std.testing.expectEqualStrings("abc", got);
}

test "liftSliceAggregate lifts bytes and image refs" {
    const raw = "hello";
    const str_fields = [_]Value{ .{ .string = raw }, .{ .int = 3 } };
    const lifted_str = liftSliceAggregate(&str_fields, "G") orelse unreachable;
    try std.testing.expectEqualStrings("hel", lifted_str.bytes);

    const ref_fields = [_]Value{ .{ .image_ref = .{ .global = inst.GlobalId.fromIndex(2) } }, .{ .int = 5 } };
    const lifted_ref = liftSliceAggregate(&ref_fields, "G") orelse unreachable;
    try std.testing.expectEqual(@as(usize, 5), lifted_ref.image_ref.len);
    try std.testing.expectEqual(@as(u32, 2), lifted_ref.image_ref.ref.global.index());
}
