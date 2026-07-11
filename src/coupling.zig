const std = @import("std");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;

/// これ以上のファイルを触るコミットは一括変更とみなして除外する
pub const max_commit_files: usize = 30;
pub const min_support: u32 = 3;
pub const min_confidence: f64 = 0.6;

pub const Pair = struct {
    a: []const u8,
    b: []const u8,
    co_changes: u32,
    confidence: f64,
};

pub fn compute(alloc: Allocator, commits: []const model.Commit) ![]Pair {
    var file_changes = std.StringHashMap(u32).init(alloc);
    var pair_counts = std.StringHashMap(u32).init(alloc);

    for (commits) |c| {
        if (c.changes.len > max_commit_files) continue;
        for (c.changes) |ch| {
            const g = try file_changes.getOrPut(ch.path);
            if (!g.found_existing) g.value_ptr.* = 0;
            g.value_ptr.* += 1;
        }
        for (c.changes, 0..) |x, i| {
            for (c.changes[i + 1 ..]) |y| {
                var lo = x.path;
                var hi = y.path;
                if (std.mem.order(u8, lo, hi) == .gt) {
                    const t = lo;
                    lo = hi;
                    hi = t;
                }
                const key = try std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ lo, hi });
                const g = try pair_counts.getOrPut(key);
                if (!g.found_existing) g.value_ptr.* = 0;
                g.value_ptr.* += 1;
            }
        }
    }

    var out: std.ArrayList(Pair) = .empty;
    var it = pair_counts.iterator();
    while (it.next()) |e| {
        const co = e.value_ptr.*;
        if (co < min_support) continue;
        var parts = std.mem.splitScalar(u8, e.key_ptr.*, 0x00);
        const a_path = parts.next().?;
        const b_path = parts.next().?;
        const ca = file_changes.get(a_path).?;
        const cb = file_changes.get(b_path).?;
        const conf = @as(f64, @floatFromInt(co)) / @as(f64, @floatFromInt(@min(ca, cb)));
        if (conf < min_confidence) continue;
        try out.append(alloc, .{ .a = a_path, .b = b_path, .co_changes = co, .confidence = conf });
    }
    std.mem.sort(Pair, out.items, {}, struct {
        fn desc(_: void, x: Pair, y: Pair) bool {
            if (x.co_changes != y.co_changes) return x.co_changes > y.co_changes;
            return x.confidence > y.confidence;
        }
    }.desc);
    return out.toOwnedSlice(alloc);
}

// ---- tests ----

fn mkCommit(a: Allocator, paths: []const []const u8) !model.Commit {
    var changes: std.ArrayList(model.FileChange) = .empty;
    for (paths) |p| try changes.append(a, .{ .path = p, .added = 1, .deleted = 0 });
    return .{
        .hash = "h",
        .author_name = "A",
        .author_email = "a@x",
        .timestamp = 0,
        .changes = try changes.toOwnedSlice(a),
    };
}

test "compute: always-co-changing pair is reported with confidence 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var commits: std.ArrayList(model.Commit) = .empty;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        try commits.append(a, try mkCommit(a, &.{ "api.zig", "api_test.zig" }));
    }
    try commits.append(a, try mkCommit(a, &.{"lonely.zig"}));

    const pairs = try compute(a, commits.items);
    try std.testing.expectEqual(@as(usize, 1), pairs.len);
    try std.testing.expectEqualStrings("api.zig", pairs[0].a);
    try std.testing.expectEqualStrings("api_test.zig", pairs[0].b);
    try std.testing.expectEqual(@as(u32, 4), pairs[0].co_changes);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), pairs[0].confidence, 0.0001);
}

test "compute: below min_support is not reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var commits: std.ArrayList(model.Commit) = .empty;
    try commits.append(a, try mkCommit(a, &.{ "x.zig", "y.zig" }));
    try commits.append(a, try mkCommit(a, &.{ "x.zig", "y.zig" }));
    const pairs = try compute(a, commits.items);
    try std.testing.expectEqual(@as(usize, 0), pairs.len);
}

test "compute: bulk commits are ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 40ファイルのコミット4回 → 全部除外され、ペアなし
    var big_paths: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        try big_paths.append(a, try std.fmt.allocPrint(a, "f{d}.zig", .{i}));
    }
    var commits: std.ArrayList(model.Commit) = .empty;
    i = 0;
    while (i < 4) : (i += 1) try commits.append(a, try mkCommit(a, big_paths.items));

    const pairs = try compute(a, commits.items);
    try std.testing.expectEqual(@as(usize, 0), pairs.len);
}
