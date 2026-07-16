const std = @import("std");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;

pub const half_life_days: f64 = 90.0;

pub const Hotspot = struct {
    path: []const u8,
    /// Recency-decayed change frequency: sum(exp(-ln2 * age_days / 90)).
    score: f64,
    changes: u32,
    last_touch: i64,
};

pub fn compute(result_alloc: Allocator, temp_alloc: Allocator, commits: []const model.Commit, now: i64) ![]Hotspot {
    var temp_state = std.heap.ArenaAllocator.init(temp_alloc);
    defer temp_state.deinit();
    const temp = temp_state.allocator();

    var index = std.StringHashMap(usize).init(temp);
    var list: std.ArrayList(Hotspot) = .empty;

    const ln2 = std.math.ln2;
    for (commits) |c| {
        const age_secs: f64 = @floatFromInt(@max(0, now - c.timestamp));
        const age_days = age_secs / 86400.0;
        const weight = std.math.exp(-ln2 * age_days / half_life_days);
        for (c.changes) |ch| {
            const gop = try index.getOrPut(ch.path);
            if (!gop.found_existing) {
                gop.value_ptr.* = list.items.len;
                try list.append(result_alloc, .{
                    .path = ch.path,
                    .score = 0,
                    .changes = 0,
                    .last_touch = c.timestamp,
                });
            }
            const h = &list.items[gop.value_ptr.*];
            h.score += weight;
            h.changes += 1;
            if (c.timestamp > h.last_touch) h.last_touch = c.timestamp;
        }
    }
    std.mem.sort(Hotspot, list.items, {}, struct {
        fn desc(_: void, x: Hotspot, y: Hotspot) bool {
            if (x.score != y.score) return x.score > y.score;
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.desc);
    return list.toOwnedSlice(result_alloc);
}

// ---- tests ----

const day: i64 = 86400;

fn commit1(alloc: Allocator, ts: i64, path: []const u8) !model.Commit {
    const changes = try alloc.alloc(model.FileChange, 1);
    changes[0] = .{ .path = path, .added = 1 };
    return .{
        .hash = "h",
        .author_name = "A",
        .author_email = "a@x",
        .timestamp = ts,
        .changes = changes,
    };
}

test "compute: one change at exactly one half-life scores ~0.5" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const now: i64 = 1_000_000_000;
    const commits = [_]model.Commit{try commit1(a, now - 90 * day, "f.zig")};
    const hs = try compute(a, std.testing.allocator, &commits, now);
    try std.testing.expectEqual(@as(usize, 1), hs.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), hs[0].score, 0.001);
    try std.testing.expectEqual(@as(u32, 1), hs[0].changes);
}

test "compute: recent activity outranks stale bulk, sorted desc" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const now: i64 = 1_000_000_000;
    // stale.zig: five changes two years ago; hot.zig: three changes in the last three days.
    var commits: std.ArrayList(model.Commit) = .empty;
    var i: i64 = 0;
    while (i < 5) : (i += 1) try commits.append(a, try commit1(a, now - 730 * day - i, "stale.zig"));
    i = 0;
    while (i < 3) : (i += 1) try commits.append(a, try commit1(a, now - i * day, "hot.zig"));

    const hs = try compute(a, std.testing.allocator, commits.items, now);
    try std.testing.expectEqual(@as(usize, 2), hs.len);
    try std.testing.expectEqualStrings("hot.zig", hs[0].path);
    try std.testing.expect(hs[0].score > hs[1].score);
    try std.testing.expectEqual(@as(u32, 5), hs[1].changes);
}
