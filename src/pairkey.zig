const std = @import("std");
const Allocator = std.mem.Allocator;

/// A "first\x00second" composite key shared by coupling and team metrics.
/// Increment existing keys without allocating and duplicate only new keys.
pub const separator: u8 = 0x00;

pub const Pair = struct {
    a: []const u8,
    b: []const u8,
};

/// Canonicalize in lexical order before incrementing an unordered pair.
pub fn bump(alloc: Allocator, map: *std.StringHashMap(u32), a: []const u8, b: []const u8) !void {
    if (std.mem.order(u8, a, b) == .gt) {
        return bumpOrdered(alloc, map, b, a);
    }
    return bumpOrdered(alloc, map, a, b);
}

/// Preserve argument order when incrementing a directed key such as directory to author.
pub fn bumpOrdered(alloc: Allocator, map: *std.StringHashMap(u32), first: []const u8, second: []const u8) !void {
    var buf: [4096]u8 = undefined;
    const total = first.len + 1 + second.len;
    const on_stack = total <= buf.len;
    const key: []const u8 = if (on_stack) blk: {
        @memcpy(buf[0..first.len], first);
        buf[first.len] = separator;
        @memcpy(buf[first.len + 1 ..][0..second.len], second);
        break :blk buf[0..total];
    } else try std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ first, second });

    if (map.getPtr(key)) |v| {
        v.* += 1;
        return;
    }
    const owned = if (on_stack) try alloc.dupe(u8, key) else key;
    try map.put(owned, 1);
}

pub fn split(key: []const u8) Pair {
    const i = std.mem.indexOfScalar(u8, key, separator).?;
    return .{ .a = key[0..i], .b = key[i + 1 ..] };
}

// ---- tests ----

test "bump canonicalizes order and counts without duplicate entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var map = std.StringHashMap(u32).init(a);
    try bump(a, &map, "b.zig", "a.zig");
    try bump(a, &map, "a.zig", "b.zig");
    try std.testing.expectEqual(@as(u32, 1), map.count());

    var it = map.iterator();
    const e = it.next().?;
    try std.testing.expectEqual(@as(u32, 2), e.value_ptr.*);
    const pk = split(e.key_ptr.*);
    try std.testing.expectEqualStrings("a.zig", pk.a);
    try std.testing.expectEqualStrings("b.zig", pk.b);
}

test "bumpOrdered keeps argument order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var map = std.StringHashMap(u32).init(a);
    try bumpOrdered(a, &map, "src", "zeta@x");
    var it = map.iterator();
    const pk = split(it.next().?.key_ptr.*);
    try std.testing.expectEqualStrings("src", pk.a);
    try std.testing.expectEqualStrings("zeta@x", pk.b);
}

test "bump falls back to heap for oversized keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long_a = try a.alloc(u8, 3000);
    @memset(long_a, 'a');
    const long_b = try a.alloc(u8, 3000);
    @memset(long_b, 'b');

    var map = std.StringHashMap(u32).init(a);
    try bump(a, &map, long_b, long_a);
    try bump(a, &map, long_a, long_b);
    try std.testing.expectEqual(@as(u32, 1), map.count());
    var it = map.iterator();
    try std.testing.expectEqual(@as(u32, 2), it.next().?.value_ptr.*);
}
