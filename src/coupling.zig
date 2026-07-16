const std = @import("std");
const model = @import("model.zig");
const pairkey = @import("pairkey.zig");
const Allocator = std.mem.Allocator;

/// Treat commits touching more files than this as bulk changes and exclude them.
pub const max_commit_files: usize = 30;
pub const min_support: u32 = 3;
pub const min_confidence: f64 = 0.6;

pub const Pair = struct {
    a: []const u8,
    b: []const u8,
    co_changes: u32,
    /// Weaker directional confidence: co_changes / max(changes_a, changes_b).
    confidence: f64,
};

pub fn compute(result_alloc: Allocator, temp_alloc: Allocator, commits: []const model.Commit) ![]Pair {
    var temp_state = std.heap.ArenaAllocator.init(temp_alloc);
    defer temp_state.deinit();
    const temp = temp_state.allocator();

    var file_changes = std.StringHashMap(u32).init(temp);
    var pair_counts = std.StringHashMap(u32).init(temp);

    for (commits) |c| {
        const original_count = if (c.original_change_count == 0) c.changes.len else c.original_change_count;
        if (original_count > max_commit_files) continue;
        for (c.changes) |ch| {
            const g = try file_changes.getOrPut(ch.path);
            if (!g.found_existing) g.value_ptr.* = 0;
            g.value_ptr.* += 1;
        }
        for (c.changes, 0..) |x, i| {
            for (c.changes[i + 1 ..]) |y| {
                try pairkey.bump(temp, &pair_counts, x.path, y.path);
            }
        }
    }

    var out: std.ArrayList(Pair) = .empty;
    var it = pair_counts.iterator();
    while (it.next()) |e| {
        const co = e.value_ptr.*;
        if (co < min_support) continue;
        const pk = pairkey.split(e.key_ptr.*);
        const a_path = file_changes.getKey(pk.a).?;
        const b_path = file_changes.getKey(pk.b).?;
        const ca = file_changes.get(a_path).?;
        const cb = file_changes.get(b_path).?;
        // Mutual confidence is the weaker of P(b|a) and P(a|b).
        const conf = @as(f64, @floatFromInt(co)) / @as(f64, @floatFromInt(@max(ca, cb)));
        if (conf < min_confidence) continue;
        try out.append(result_alloc, .{ .a = a_path, .b = b_path, .co_changes = co, .confidence = conf });
    }
    std.mem.sort(Pair, out.items, {}, struct {
        fn desc(_: void, x: Pair, y: Pair) bool {
            if (x.co_changes != y.co_changes) return x.co_changes > y.co_changes;
            if (x.confidence != y.confidence) return x.confidence > y.confidence;
            const a_order = std.mem.order(u8, x.a, y.a);
            if (a_order != .eq) return a_order == .lt;
            return std.mem.order(u8, x.b, y.b) == .lt;
        }
    }.desc);
    return out.toOwnedSlice(result_alloc);
}

// ---- tests ----

fn mkCommit(a: Allocator, paths: []const []const u8) !model.Commit {
    var changes: std.ArrayList(model.FileChange) = .empty;
    for (paths) |p| try changes.append(a, .{ .path = p, .added = 1 });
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

    const pairs = try compute(a, std.testing.allocator, commits.items);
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
    const pairs = try compute(a, std.testing.allocator, commits.items);
    try std.testing.expectEqual(@as(usize, 0), pairs.len);
}

test "compute: bulk commits are ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Four 40-file commits are all excluded, leaving no pairs.
    var big_paths: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        try big_paths.append(a, try std.fmt.allocPrint(a, "f{d}.zig", .{i}));
    }
    var commits: std.ArrayList(model.Commit) = .empty;
    i = 0;
    while (i < 4) : (i += 1) try commits.append(a, try mkCommit(a, big_paths.items));

    const pairs = try compute(a, std.testing.allocator, commits.items);
    try std.testing.expectEqual(@as(usize, 0), pairs.len);
}

test "compute: high support but low confidence is filtered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // a.zig and b.zig change together three times, satisfying support, but each also
    // changes alone three times, so confidence = 3/6 = 0.5 < 0.6.
    var commits: std.ArrayList(model.Commit) = .empty;
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        try commits.append(a, try mkCommit(a, &.{ "a.zig", "b.zig" }));
        try commits.append(a, try mkCommit(a, &.{"a.zig"}));
        try commits.append(a, try mkCommit(a, &.{"b.zig"}));
    }
    const pairs = try compute(a, std.testing.allocator, commits.items);
    try std.testing.expectEqual(@as(usize, 0), pairs.len);
}

test "compute: one-way dependency is not reported as mutual coupling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var commits: std.ArrayList(model.Commit) = .empty;
    var i: usize = 0;
    while (i < 3) : (i += 1) try commits.append(a, try mkCommit(a, &.{ "common.zig", "rare.zig" }));
    while (i < 10) : (i += 1) try commits.append(a, try mkCommit(a, &.{"common.zig"}));

    const pairs = try compute(a, std.testing.allocator, commits.items);
    try std.testing.expectEqual(@as(usize, 0), pairs.len);
}

test "compute: bulk detection uses the unfiltered path count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var commits: [3]model.Commit = undefined;
    for (&commits) |*commit| {
        commit.* = try mkCommit(a, &.{ "a.zig", "b.zig" });
        commit.original_change_count = 40;
    }

    const pairs = try compute(a, std.testing.allocator, &commits);
    try std.testing.expectEqual(@as(usize, 0), pairs.len);
}
