const std = @import("std");
const author_identity = @import("identity.zig");
const model = @import("model.zig");
const pairkey = @import("pairkey.zig");
const Allocator = std.mem.Allocator;

pub const active_window_days: i64 = 90;

pub const DirOwner = struct {
    dir: []const u8,
    author: []const u8,
    commits: u32,
    total_commits: u32,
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

pub fn compute(result_alloc: Allocator, temp_alloc: Allocator, commits: []const model.Commit, now: i64) !TeamReport {
    var temp_state = std.heap.ArenaAllocator.init(temp_alloc);
    defer temp_state.deinit();
    const temp = temp_state.allocator();

    const AuthorActivity = struct {
        name: []const u8,
        timestamp: i64,
        is_bot: bool,
    };
    const DirLead = struct {
        email: []const u8,
        commits: u32,
    };
    var last_seen = std.StringHashMap(AuthorActivity).init(temp);
    // "dir\x00author" -> commit count; dir -> total commit count
    var dir_author = std.StringHashMap(u32).init(temp);
    var dir_total = std.StringHashMap(u32).init(temp);
    var dir_human_total = std.StringHashMap(u32).init(temp);
    // file -> set of authors
    var file_authors = std.StringHashMap(std.StringHashMap(void)).init(temp);
    var seen_dirs = std.StringHashMap(void).init(temp);

    for (commits) |c| {
        const is_bot = author_identity.isBot(c.author_name, c.author_email);
        const ls = try last_seen.getOrPut(c.author_email);
        if (!ls.found_existing or ls.value_ptr.timestamp < c.timestamp) {
            ls.value_ptr.* = .{ .name = c.author_name, .timestamp = c.timestamp, .is_bot = is_bot };
        }

        seen_dirs.clearRetainingCapacity();
        for (c.changes) |ch| {
            const dir = topDir(ch.path);
            if (!seen_dirs.contains(dir)) {
                try seen_dirs.put(dir, {});
                try pairkey.bumpOrdered(temp, &dir_author, dir, c.author_email);
                const t = try dir_total.getOrPut(dir);
                if (!t.found_existing) t.value_ptr.* = 0;
                t.value_ptr.* += 1;
                if (!is_bot) {
                    const ht = try dir_human_total.getOrPut(dir);
                    if (!ht.found_existing) ht.value_ptr.* = 0;
                    ht.value_ptr.* += 1;
                }
            }
            const fg = try file_authors.getOrPut(ch.path);
            if (!fg.found_existing) fg.value_ptr.* = std.StringHashMap(void).init(temp);
            try fg.value_ptr.put(c.author_email, {});
        }
    }

    // Most frequent author in each directory.
    var best = std.StringHashMap(DirLead).init(temp);
    var dit = dir_author.iterator();
    while (dit.next()) |e| {
        const pk = pairkey.split(e.key_ptr.*);
        const dir = pk.a;
        const email = pk.b;
        const count = e.value_ptr.*;
        const human_total = dir_human_total.get(dir) orelse 0;
        if (human_total > 0 and last_seen.get(email).?.is_bot) continue;
        const g = try best.getOrPut(dir);
        if (!g.found_existing or g.value_ptr.commits < count or
            (g.value_ptr.commits == count and std.mem.order(u8, email, g.value_ptr.email) == .lt))
        {
            g.value_ptr.* = .{ .email = email, .commits = count };
        }
    }
    var owners: std.ArrayList(DirOwner) = .empty;
    var bit = best.iterator();
    while (bit.next()) |e| {
        const lead = e.value_ptr.*;
        const dir = e.key_ptr.*;
        const stable_dir = dir_total.getKey(dir).?;
        const human_total = dir_human_total.get(dir) orelse 0;
        const total = if (human_total > 0) human_total else dir_total.get(dir).?;
        try owners.append(result_alloc, .{
            .dir = stable_dir,
            .author = last_seen.get(lead.email).?.name,
            .commits = lead.commits,
            .total_commits = total,
            .share = @as(f64, @floatFromInt(lead.commits)) / @as(f64, @floatFromInt(total)),
        });
    }
    std.mem.sort(DirOwner, owners.items, {}, struct {
        fn asc(_: void, x: DirOwner, y: DirOwner) bool {
            return std.mem.order(u8, x.dir, y.dir) == .lt;
        }
    }.asc);

    // Collaboration: author pairs for each file.
    var pair_files = std.StringHashMap(u32).init(temp);
    var names: std.ArrayList([]const u8) = .empty;
    var fit = file_authors.iterator();
    while (fit.next()) |fe| {
        names.clearRetainingCapacity();
        var has_human = false;
        var human_it = fe.value_ptr.keyIterator();
        while (human_it.next()) |email| {
            if (!last_seen.get(email.*).?.is_bot) {
                has_human = true;
                break;
            }
        }
        var ait = fe.value_ptr.keyIterator();
        while (ait.next()) |email| {
            if (has_human and last_seen.get(email.*).?.is_bot) continue;
            try names.append(temp, email.*);
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn asc(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.asc);
        for (names.items, 0..) |x, i| {
            for (names.items[i + 1 ..]) |y| {
                try pairkey.bump(temp, &pair_files, x, y);
            }
        }
    }
    var collabs: std.ArrayList(Collaboration) = .empty;
    var pit = pair_files.iterator();
    while (pit.next()) |e| {
        const pk = pairkey.split(e.key_ptr.*);
        try collabs.append(result_alloc, .{
            .a = last_seen.get(pk.a).?.name,
            .b = last_seen.get(pk.b).?.name,
            .shared_files = e.value_ptr.*,
        });
    }
    std.mem.sort(Collaboration, collabs.items, {}, struct {
        fn desc(_: void, x: Collaboration, y: Collaboration) bool {
            if (x.shared_files != y.shared_files) return x.shared_files > y.shared_files;
            const a_order = std.mem.order(u8, x.a, y.a);
            if (a_order != .eq) return a_order == .lt;
            return std.mem.order(u8, x.b, y.b) == .lt;
        }
    }.desc);

    // Author activity.
    var has_human = false;
    var activity_it = last_seen.valueIterator();
    while (activity_it.next()) |activity| {
        if (!activity.is_bot) {
            has_human = true;
            break;
        }
    }
    var author_count: u32 = 0;
    var active: u32 = 0;
    var lit = last_seen.valueIterator();
    while (lit.next()) |activity| {
        if (has_human and activity.is_bot) continue;
        author_count += 1;
        if (now - activity.timestamp <= active_window_days * 86400) active += 1;
    }

    return .{
        .author_count = author_count,
        .active_authors_90d = active,
        .dir_owners = try owners.toOwnedSlice(result_alloc),
        .collaborations = try collabs.toOwnedSlice(result_alloc),
    };
}

// ---- tests ----

const day: i64 = 86400;

fn mkCommit(a: Allocator, email: []const u8, path: []const u8, ts: i64) !model.Commit {
    return mkNamedCommit(a, email, email, path, ts);
}

fn mkNamedCommit(a: Allocator, name: []const u8, email: []const u8, path: []const u8, ts: i64) !model.Commit {
    const changes = try a.alloc(model.FileChange, 1);
    changes[0] = .{ .path = path, .added = 1 };
    return .{
        .hash = "h",
        .author_name = name,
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
        // frontend/: two recent commits by Alice and one year-old commit by Bob.
        try mkCommit(a, "alice@x", "frontend/app.ts", now - 5 * day),
        try mkCommit(a, "alice@x", "frontend/app.ts", now - 3 * day),
        try mkCommit(a, "bob@x", "frontend/app.ts", now - 365 * day),
        // backend/: Bob only.
        try mkCommit(a, "bob@x", "backend/api.go", now - 365 * day),
        // root file
        try mkCommit(a, "alice@x", "Makefile", now - 1 * day),
    };
    const rep = try compute(a, std.testing.allocator, &commits, now);

    try std.testing.expectEqual(@as(u32, 2), rep.author_count);
    try std.testing.expectEqual(@as(u32, 1), rep.active_authors_90d); // Alice only.

    // Directory name order: (root), backend, frontend.
    try std.testing.expectEqual(@as(usize, 3), rep.dir_owners.len);
    try std.testing.expectEqualStrings("(root)", rep.dir_owners[0].dir);
    try std.testing.expectEqualStrings("backend", rep.dir_owners[1].dir);
    try std.testing.expectEqualStrings("bob@x", rep.dir_owners[1].author);
    try std.testing.expectEqualStrings("frontend", rep.dir_owners[2].dir);
    try std.testing.expectEqualStrings("alice@x", rep.dir_owners[2].author);
    try std.testing.expectEqual(@as(u32, 2), rep.dir_owners[2].commits);
    try std.testing.expectEqual(@as(u32, 3), rep.dir_owners[2].total_commits);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0 / 3.0), rep.dir_owners[2].share, 0.0001);

    // Alice and Bob both contribute to frontend/app.ts.
    try std.testing.expectEqual(@as(usize, 1), rep.collaborations.len);
    try std.testing.expectEqual(@as(u32, 1), rep.collaborations[0].shared_files);
}

test "compute: directory lead ties use author email for deterministic ownership" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const commits = [_]model.Commit{
        try mkNamedCommit(a, "Zeta", "zeta@x", "src/a.zig", 1),
        try mkNamedCommit(a, "Alpha", "alpha@x", "src/b.zig", 2),
    };
    const rep = try compute(a, std.testing.allocator, &commits, 2);
    try std.testing.expectEqualStrings("Alpha", rep.dir_owners[0].author);
}

test "compute: reports author names without merging email identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const commits = [_]model.Commit{
        try mkNamedCommit(a, "Alice", "alice@x", "src/app.zig", 1),
        try mkNamedCommit(a, "Bob", "bob@x", "src/app.zig", 2),
    };
    const rep = try compute(a, std.testing.allocator, &commits, 2);
    try std.testing.expectEqual(@as(u32, 2), rep.author_count);
    try std.testing.expectEqualStrings("Alice", rep.dir_owners[0].author);
    try std.testing.expectEqualStrings("Alice", rep.collaborations[0].a);
    try std.testing.expectEqualStrings("Bob", rep.collaborations[0].b);
}

test "compute: prefers humans by scope and preserves bot-only directories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const now: i64 = 1_000_000_000;
    const commits = [_]model.Commit{
        try mkNamedCommit(a, "claude[bot]", "claude[bot]@x", "src/app.zig", now),
        try mkNamedCommit(a, "claude[bot]", "claude[bot]@x", "src/app.zig", now - 1),
        try mkNamedCommit(a, "Alice", "alice@x", "src/app.zig", now),
        try mkNamedCommit(a, "claude[bot]", "claude[bot]@x", "generated/out.zig", now),
    };
    const rep = try compute(a, std.testing.allocator, &commits, now);
    try std.testing.expectEqual(@as(u32, 1), rep.author_count);
    try std.testing.expectEqual(@as(u32, 1), rep.active_authors_90d);
    try std.testing.expectEqual(@as(usize, 0), rep.collaborations.len);

    try std.testing.expectEqualStrings("generated", rep.dir_owners[0].dir);
    try std.testing.expectEqualStrings("claude[bot]", rep.dir_owners[0].author);
    try std.testing.expectEqual(@as(u32, 1), rep.dir_owners[0].total_commits);
    try std.testing.expectEqualStrings("src", rep.dir_owners[1].dir);
    try std.testing.expectEqualStrings("Alice", rep.dir_owners[1].author);
    try std.testing.expectEqual(@as(u32, 1), rep.dir_owners[1].total_commits);
    try std.testing.expectApproxEqAbs(@as(f64, 1), rep.dir_owners[1].share, 0.0001);
}

test "compute: preserves authors and activity in a bot-only repository" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const now: i64 = 1_000_000_000;
    const commits = [_]model.Commit{
        try mkNamedCommit(a, "dependabot[bot]", "dependabot[bot]@x", "deps/package.json", now),
    };
    const rep = try compute(a, std.testing.allocator, &commits, now);
    try std.testing.expectEqual(@as(u32, 1), rep.author_count);
    try std.testing.expectEqual(@as(u32, 1), rep.active_authors_90d);
    try std.testing.expectEqualStrings("dependabot[bot]", rep.dir_owners[0].author);
    try std.testing.expectEqual(@as(u32, 1), rep.dir_owners[0].total_commits);
}
