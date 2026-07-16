const std = @import("std");
const hotspot = @import("hotspot.zig");
const ownership = @import("ownership.zig");
const structure = @import("structure.zig");
const Allocator = std.mem.Allocator;

pub const RiskEntry = struct {
    path: []const u8,
    /// Repository-relative priority normalized to 0..1.
    risk: f64,
    hotspot_score: f64,
    owner: []const u8,
    owner_share: f64,
    lines: u32,
};

pub fn compute(
    result_alloc: Allocator,
    temp_alloc: Allocator,
    hotspots: []const hotspot.Hotspot,
    own: []const ownership.FileOwnership,
    files: []const structure.FileInfo,
) ![]RiskEntry {
    var temp_state = std.heap.ArenaAllocator.init(temp_alloc);
    defer temp_state.deinit();
    const temp = temp_state.allocator();

    var own_map = std.StringHashMap(ownership.FileOwnership).init(temp);
    for (own) |o| try own_map.put(o.path, o);
    var lines_map = std.StringHashMap(u32).init(temp);
    for (files) |f| try lines_map.put(f.path, f.lines);

    var max_score: f64 = 0;
    for (hotspots) |h| {
        if (lines_map.contains(h.path) and h.score > max_score) max_score = h.score;
    }

    var out: std.ArrayList(RiskEntry) = .empty;
    for (hotspots) |h| {
        const o = own_map.get(h.path) orelse continue;
        const lines = lines_map.get(h.path) orelse continue; // Exclude files that exist only in history.
        const hot_norm: f64 = if (max_score == 0) 0 else @log(1.0 + h.score) / @log(1.0 + max_score);
        const size_norm = @min(1.0, @as(f64, @floatFromInt(lines)) / 1000.0);
        try out.append(result_alloc, .{
            .path = h.path,
            .risk = hot_norm * (0.4 + 0.6 * o.owner_share) * (0.4 + 0.6 * size_norm),
            .hotspot_score = h.score,
            .owner = o.owner,
            .owner_share = o.owner_share,
            .lines = lines,
        });
    }
    std.mem.sort(RiskEntry, out.items, {}, struct {
        fn desc(_: void, x: RiskEntry, y: RiskEntry) bool {
            if (x.risk != y.risk) return x.risk > y.risk;
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.desc);
    return out.toOwnedSlice(result_alloc);
}

// ---- tests ----

test "compute: hot+concentrated+large outranks hot+shared+small; deleted files excluded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const hotspots = [_]hotspot.Hotspot{
        .{ .path = "big.zig", .score = 10, .changes = 10, .last_touch = 0 },
        .{ .path = "small.zig", .score = 10, .changes = 10, .last_touch = 0 },
        .{ .path = "gone.zig", .score = 99, .changes = 99, .last_touch = 0 },
    };
    const own = [_]ownership.FileOwnership{
        .{ .path = "big.zig", .owner = "alice@x", .owner_share = 1.0, .author_count = 1, .changes = 10, .is_silo = true },
        .{ .path = "small.zig", .owner = "bob@x", .owner_share = 0.5, .author_count = 2, .changes = 10, .is_silo = false },
        .{ .path = "gone.zig", .owner = "alice@x", .owner_share = 1.0, .author_count = 1, .changes = 99, .is_silo = true },
    };
    const files = [_]structure.FileInfo{
        .{ .path = "big.zig", .lines = 1000 },
        .{ .path = "small.zig", .lines = 100 },
        // gone.zig is not in the working tree.
    };
    const risks = try compute(a, std.testing.allocator, &hotspots, &own, &files);

    try std.testing.expectEqual(@as(usize, 2), risks.len);
    try std.testing.expectEqualStrings("big.zig", risks[0].path);
    // big: 1.0 * (0.4+0.6*1.0) * (0.4+0.6*1.0) = 1.0
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), risks[0].risk, 0.0001);
    // small: 1.0 * (0.4+0.6*0.5) * (0.4+0.6*0.1) = 0.7 * 0.46 = 0.322
    try std.testing.expectApproxEqAbs(@as(f64, 0.322), risks[1].risk, 0.0001);
}

test "compute: no hotspot present in working tree yields empty ranking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const hotspots = [_]hotspot.Hotspot{
        .{ .path = "gone.zig", .score = 5, .changes = 5, .last_touch = 0 },
    };
    const own = [_]ownership.FileOwnership{
        .{ .path = "gone.zig", .owner = "a@x", .owner_share = 1.0, .author_count = 1, .changes = 5, .is_silo = true },
    };
    const files = [_]structure.FileInfo{};
    const risks = try compute(a, std.testing.allocator, &hotspots, &own, &files);
    try std.testing.expectEqual(@as(usize, 0), risks.len);
}

test "compute: logarithmic hotspot normalization limits outlier distortion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const hotspots = [_]hotspot.Hotspot{
        .{ .path = "outlier.zig", .score = 1000, .changes = 1000, .last_touch = 0 },
        .{ .path = "normal.zig", .score = 10, .changes = 10, .last_touch = 0 },
    };
    const own = [_]ownership.FileOwnership{
        .{ .path = "outlier.zig", .owner = "a", .owner_share = 1, .author_count = 1, .changes = 1000, .is_silo = true },
        .{ .path = "normal.zig", .owner = "a", .owner_share = 1, .author_count = 1, .changes = 10, .is_silo = true },
    };
    const files = [_]structure.FileInfo{
        .{ .path = "outlier.zig", .lines = 1000 },
        .{ .path = "normal.zig", .lines = 1000 },
    };

    const risks = try compute(a, std.testing.allocator, &hotspots, &own, &files);
    try std.testing.expect(risks[1].risk > 0.3);
}
