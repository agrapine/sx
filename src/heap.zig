//! The allocator the compiler process runs on.
//!
//! A request up to `max_small` bytes is rounded up to a size class and served
//! from that class's free list, or bumped off the current chunk when the list
//! is empty. A freed block goes back on its class's list, so the next request
//! of that class reuses it. Anything larger, or aligned beyond
//! `block_alignment`, is mapped from the system and unmapped when freed.
//!
//! A block carries no header: `free` and `resize` recover the class from the
//! slice's length, so a slice must come back with the length it was handed out
//! or last resized to. With runtime safety on a `Header` precedes each block
//! and a slice that comes back otherwise panics.
//!
//! The state is global and unlocked: the compiler allocates from one thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const PageAllocator = std.heap.PageAllocator;

pub const allocator: Allocator = .{ .ptr = undefined, .vtable = &vtable };

const vtable: Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

const unit_shift = 4;
const block_alignment: Alignment = .fromByteUnits(1 << unit_shift);
const max_small = 64 * 1024;
const class_count = classIndex(max_small) + 1;
const chunk_len = 1024 * 1024;

const Node = struct { next: ?*Node };

var free_lists: [class_count]?*Node = @splat(null);
var chunk_next: usize = 0;
var chunk_end: usize = 0;

const checked = std.debug.runtime_safety;

/// Shares the block's first word with `Node.next`, which a free block's
/// `state` outlives.
const Header = extern struct {
    len: usize,
    state: State,

    const State = enum(usize) { live = 0x6576696c_6576696c, free = 0x65657266_65657266, _ };

    fn of(memory: []u8) *Header {
        const header: *Header = @ptrCast(@alignCast(memory.ptr - header_len));
        if (header.state != .live) @panic("heap: the block is not live");
        if (header.len != memory.len) @panic("heap: the block has another length");
        return header;
    }
};

const header_len = if (checked) @sizeOf(Header) else 0;

var owner: ?std.Thread.Id = null;

/// Makes the calling thread the one that allocates: the forked child of a
/// process runs on a thread of another id.
pub fn adoptThread() void {
    if (!checked) return;
    owner = std.Thread.getCurrentId();
}

pub fn ownsThread() bool {
    if (!checked) return false;
    return owner != null and owner.? == std.Thread.getCurrentId();
}

fn enter() void {
    if (!checked) return;
    const thread = std.Thread.getCurrentId();
    if ((owner orelse thread) != thread) @panic("heap: a second thread allocates");
    owner = thread;
}

/// Classes are `1 << unit_shift` bytes apart up to eight units, then four to
/// each doubling.
fn classIndex(len: usize) usize {
    const units = (len - 1) >> unit_shift;
    const shift: std.math.Log2Int(usize) = @intCast(std.math.log2_int(usize, units | 7) - 2);
    return @as(usize, shift) * 4 + (units >> shift);
}

fn classSize(class: usize) usize {
    const shift = if (class < 8) 0 else class / 4 - 1;
    return (class - shift * 4 + 1) << @intCast(shift + unit_shift);
}

fn overAligned(alignment: Alignment) bool {
    return @intFromEnum(alignment) > unit_shift;
}

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    enter();
    if (overAligned(alignment)) {
        @branchHint(.unlikely);
        return PageAllocator.map(len, alignment);
    }
    const block = allocBlock(len + header_len) orelse return null;
    if (checked) @as(*Header, @ptrCast(@alignCast(block))).* = .{ .len = len, .state = .live };
    return block + header_len;
}

fn allocBlock(len: usize) ?[*]u8 {
    if (len > max_small) {
        @branchHint(.unlikely);
        return PageAllocator.map(len, block_alignment);
    }
    const class = classIndex(len);
    if (free_lists[class]) |node| {
        @branchHint(.likely);
        free_lists[class] = node.next;
        return @ptrCast(node);
    }
    const size = classSize(class);
    if (chunk_end - chunk_next < size) {
        @branchHint(.unlikely);
        const chunk = PageAllocator.map(chunk_len, block_alignment) orelse return null;
        chunk_next = @intFromPtr(chunk);
        chunk_end = chunk_next + chunk_len;
    }
    const block: [*]u8 = @ptrFromInt(chunk_next);
    chunk_next += size;
    return block;
}

fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) bool {
    return regrow(memory, alignment, new_len, false) != null;
}

fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) ?[*]u8 {
    return regrow(memory, alignment, new_len, true);
}

fn regrow(memory: []u8, alignment: Alignment, new_len: usize, may_move: bool) ?[*]u8 {
    enter();
    if (overAligned(alignment)) return PageAllocator.realloc(memory, alignment, new_len, may_move);
    if (checked) _ = Header.of(memory);
    const len = memory.len + header_len;
    const new = new_len + header_len;
    const block = memory.ptr - header_len;
    const regrown = if (len > max_small)
        (if (new > max_small) PageAllocator.realloc(block[0..len], block_alignment, new, may_move) else null)
    else
        (if (new <= max_small and classIndex(new) == classIndex(len)) block else null);
    const moved = regrown orelse return null;
    if (checked) @as(*Header, @ptrCast(@alignCast(moved))).len = new_len;
    return moved + header_len;
}

fn free(_: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
    enter();
    if (overAligned(alignment)) {
        @branchHint(.unlikely);
        return PageAllocator.unmap(@alignCast(memory));
    }
    if (checked) Header.of(memory).state = .free;
    const len = memory.len + header_len;
    const block = memory.ptr - header_len;
    if (len > max_small) {
        @branchHint(.unlikely);
        return PageAllocator.unmap(@alignCast(block[0..len]));
    }
    const node: *Node = @ptrCast(@alignCast(block));
    const class = classIndex(len);
    node.next = free_lists[class];
    free_lists[class] = node;
}

test "a size class holds every length that maps to it and the class below does not" {
    var len: usize = 1;
    while (len <= max_small) : (len += 1) {
        const class = classIndex(len);
        try std.testing.expect(classSize(class) >= len);
        try std.testing.expect(class == 0 or classSize(class - 1) < len);
    }
}

test "a freed block serves the next request of its class" {
    const first = try allocator.alloc(u8, 100);
    const other = try allocator.alloc(u8, 100);
    defer allocator.free(other);
    allocator.free(first);
    const second = try allocator.alloc(u8, 110);
    defer allocator.free(second);
    try std.testing.expectEqual(first.ptr, second.ptr);
}

test "live blocks keep their bytes while others are allocated, resized and freed" {
    const Live = struct {
        bytes: []u8,
        fill: u8,

        fn intact(live: @This()) bool {
            return std.mem.allEqual(u8, live.bytes, live.fill);
        }
    };
    var prng = std.Random.DefaultPrng.init(0);
    const random = prng.random();
    var live: [256]?Live = @splat(null);
    defer for (live) |slot| if (slot) |block| allocator.free(block.bytes);
    for (0..20_000) |step| {
        // Mostly small lengths, with one in eight around and past `max_small`.
        const len = if (random.uintLessThan(u8, 8) == 0)
            random.intRangeAtMost(usize, max_small - 64, 3 * max_small)
        else
            random.intRangeAtMost(usize, 1, 2048);
        const slot = &live[random.uintLessThan(usize, live.len)];
        const fill: u8 = @truncate(step);
        if (slot.*) |block| {
            try std.testing.expect(block.intact());
            if (random.boolean()) {
                allocator.free(block.bytes);
                slot.* = null;
                continue;
            }
            const kept = @min(len, block.bytes.len);
            const bytes = try allocator.realloc(block.bytes, len);
            try std.testing.expect(std.mem.allEqual(u8, bytes[0..kept], block.fill));
            @memset(bytes, fill);
            slot.* = .{ .bytes = bytes, .fill = fill };
        } else {
            const bytes = try allocator.alloc(u8, len);
            @memset(bytes, fill);
            slot.* = .{ .bytes = bytes, .fill = fill };
        }
    }
    for (live) |slot| if (slot) |block| try std.testing.expect(block.intact());
}
