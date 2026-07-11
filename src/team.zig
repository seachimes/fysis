const std = @import("std");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;

pub const active_window_days: i64 = 90;

pub const DirOwner = struct {
    dir: []const u8,
    author: []const u8,
    commits: u32,
    share: f64,
};

pub const Collaboration = struct {
    a: []const u8,
    b: []const u8,
    shared_files: u32,
};

pub const TeamReport = struct {
    author_count: u32,
    active_authors_90d: u32,
    dir_owners: []DirOwner,
    collaborations: []Collaboration,
};

fn topDir(path: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, path, '/')) |i| return path[0..i];
    return "(root)";
}

pub fn compute(alloc: Allocator, commits: []const model.Commit, now: i64) !TeamReport {
    var last_seen = std.StringHashMap(i64).init(alloc); // author -> 最終コミット時刻
    // "dir\x00author" -> commit数 / dir -> commit総数
    var dir_author = std.StringHashMap(u32).init(alloc);
    var dir_total = std.StringHashMap(u32).init(alloc);
    // file -> 著者集合
    var file_authors = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    for (commits) |c| {
        const ls = try last_seen.getOrPut(c.author_email);
        if (!ls.found_existing or ls.value_ptr.* < c.timestamp) ls.value_ptr.* = c.timestamp;

        var seen_dirs = std.StringHashMap(void).init(alloc);
        for (c.changes) |ch| {
            const dir = topDir(ch.path);
            if (!seen_dirs.contains(dir)) {
                try seen_dirs.put(dir, {});
                const key = try std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ dir, c.author_email });
                const g = try dir_author.getOrPut(key);
                if (!g.found_existing) g.value_ptr.* = 0;
                g.value_ptr.* += 1;
                const t = try dir_total.getOrPut(dir);
                if (!t.found_existing) t.value_ptr.* = 0;
                t.value_ptr.* += 1;
            }
            const fg = try file_authors.getOrPut(ch.path);
            if (!fg.found_existing) fg.value_ptr.* = std.StringHashMap(void).init(alloc);
            try fg.value_ptr.put(c.author_email, {});
        }
    }

    // dirごとの最多著者
    var best = std.StringHashMap(DirOwner).init(alloc);
    var dit = dir_author.iterator();
    while (dit.next()) |e| {
        var parts = std.mem.splitScalar(u8, e.key_ptr.*, 0x00);
        const dir = parts.next().?;
        const author = parts.next().?;
        const count = e.value_ptr.*;
        const g = try best.getOrPut(dir);
        if (!g.found_existing or g.value_ptr.commits < count) {
            g.value_ptr.* = .{ .dir = dir, .author = author, .commits = count, .share = 0 };
        }
    }
    var owners: std.ArrayList(DirOwner) = .empty;
    var bit = best.iterator();
    while (bit.next()) |e| {
        var o = e.value_ptr.*;
        const total = dir_total.get(o.dir).?;
        o.share = @as(f64, @floatFromInt(o.commits)) / @as(f64, @floatFromInt(total));
        try owners.append(alloc, o);
    }
    std.mem.sort(DirOwner, owners.items, {}, struct {
        fn asc(_: void, x: DirOwner, y: DirOwner) bool {
            return std.mem.order(u8, x.dir, y.dir) == .lt;
        }
    }.asc);

    // コラボレーション: ファイルごとの著者ペア
    var pair_files = std.StringHashMap(u32).init(alloc);
    var fit = file_authors.iterator();
    while (fit.next()) |fe| {
        var names: std.ArrayList([]const u8) = .empty;
        var ait = fe.value_ptr.keyIterator();
        while (ait.next()) |k| try names.append(alloc, k.*);
        std.mem.sort([]const u8, names.items, {}, struct {
            fn asc(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.asc);
        for (names.items, 0..) |x, i| {
            for (names.items[i + 1 ..]) |y| {
                const key = try std.fmt.allocPrint(alloc, "{s}\x00{s}", .{ x, y });
                const g = try pair_files.getOrPut(key);
                if (!g.found_existing) g.value_ptr.* = 0;
                g.value_ptr.* += 1;
            }
        }
    }
    var collabs: std.ArrayList(Collaboration) = .empty;
    var pit = pair_files.iterator();
    while (pit.next()) |e| {
        var parts = std.mem.splitScalar(u8, e.key_ptr.*, 0x00);
        try collabs.append(alloc, .{
            .a = parts.next().?,
            .b = parts.next().?,
            .shared_files = e.value_ptr.*,
        });
    }
    std.mem.sort(Collaboration, collabs.items, {}, struct {
        fn desc(_: void, x: Collaboration, y: Collaboration) bool {
            return x.shared_files > y.shared_files;
        }
    }.desc);

    // 活動状況
    var active: u32 = 0;
    var lit = last_seen.valueIterator();
    while (lit.next()) |ts| {
        if (now - ts.* <= active_window_days * 86400) active += 1;
    }

    return .{
        .author_count = last_seen.count(),
        .active_authors_90d = active,
        .dir_owners = try owners.toOwnedSlice(alloc),
        .collaborations = try collabs.toOwnedSlice(alloc),
    };
}

// ---- tests ----

const day: i64 = 86400;

fn mkCommit(a: Allocator, email: []const u8, path: []const u8, ts: i64) !model.Commit {
    const changes = try a.alloc(model.FileChange, 1);
    changes[0] = .{ .path = path, .added = 1, .deleted = 0 };
    return .{
        .hash = "h",
        .author_name = email,
        .author_email = email,
        .timestamp = ts,
        .changes = changes,
    };
}

test "compute: dir owners, activity, collaborations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const now: i64 = 1_000_000_000;
    var commits: [5]model.Commit = .{
        // frontend/: alice 2コミット(直近), bob 1コミット(1年前)
        try mkCommit(a, "alice@x", "frontend/app.ts", now - 5 * day),
        try mkCommit(a, "alice@x", "frontend/app.ts", now - 3 * day),
        try mkCommit(a, "bob@x", "frontend/app.ts", now - 365 * day),
        // backend/: bob のみ
        try mkCommit(a, "bob@x", "backend/api.go", now - 365 * day),
        // root file
        try mkCommit(a, "alice@x", "Makefile", now - 1 * day),
    };
    const rep = try compute(a, &commits, now);

    try std.testing.expectEqual(@as(u32, 2), rep.author_count);
    try std.testing.expectEqual(@as(u32, 1), rep.active_authors_90d); // aliceのみ

    // dir名昇順: (root), backend, frontend
    try std.testing.expectEqual(@as(usize, 3), rep.dir_owners.len);
    try std.testing.expectEqualStrings("(root)", rep.dir_owners[0].dir);
    try std.testing.expectEqualStrings("backend", rep.dir_owners[1].dir);
    try std.testing.expectEqualStrings("bob@x", rep.dir_owners[1].author);
    try std.testing.expectEqualStrings("frontend", rep.dir_owners[2].dir);
    try std.testing.expectEqualStrings("alice@x", rep.dir_owners[2].author);
    try std.testing.expectEqual(@as(u32, 2), rep.dir_owners[2].commits);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0 / 3.0), rep.dir_owners[2].share, 0.0001);

    // alice と bob は frontend/app.ts を共有
    try std.testing.expectEqual(@as(usize, 1), rep.collaborations.len);
    try std.testing.expectEqual(@as(u32, 1), rep.collaborations[0].shared_files);
}
