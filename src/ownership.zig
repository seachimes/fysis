const std = @import("std");
const author_identity = @import("identity.zig");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;

pub const silo_share_threshold: f64 = 0.75;
pub const silo_min_changes: u32 = 3;

pub const FileOwnership = struct {
    path: []const u8,
    /// Display name of the largest contributor.
    owner: []const u8,
    owner_share: f64,
    author_count: u32,
    changes: u32,
    is_silo: bool,
};

pub const AuthorFiles = struct {
    author: []const u8,
    owned_files: u32,
};

pub const OwnershipReport = struct {
    files: []FileOwnership,
    bus_factor: u32,
    top_authors: []AuthorFiles,
};

pub fn compute(result_alloc: Allocator, temp_alloc: Allocator, commits: []const model.Commit) !OwnershipReport {
    var temp_state = std.heap.ArenaAllocator.init(temp_alloc);
    defer temp_state.deinit();
    const temp = temp_state.allocator();

    const AuthorIdentity = struct {
        name: []const u8,
        last_touch: i64,
        is_bot: bool,
    };
    const Contribution = struct {
        weight: u64,
        changes: u32,
    };
    const FileAcc = struct {
        authors: std.StringHashMap(Contribution),
    };
    var files = std.StringHashMap(FileAcc).init(temp);
    var identities = std.StringHashMap(AuthorIdentity).init(temp);

    for (commits) |c| {
        const identity_entry = try identities.getOrPut(c.author_email);
        if (!identity_entry.found_existing or identity_entry.value_ptr.last_touch < c.timestamp) {
            identity_entry.value_ptr.* = .{
                .name = c.author_name,
                .last_touch = c.timestamp,
                .is_bot = author_identity.isBot(c.author_name, c.author_email),
            };
        }
        for (c.changes) |ch| {
            const gop = try files.getOrPut(ch.path);
            if (!gop.found_existing) gop.value_ptr.* = .{
                .authors = std.StringHashMap(Contribution).init(temp),
            };
            const ag = try gop.value_ptr.authors.getOrPut(c.author_email);
            if (!ag.found_existing) ag.value_ptr.* = .{ .weight = 0, .changes = 0 };
            ag.value_ptr.weight += @as(u64, ch.added) + 1;
            ag.value_ptr.changes += 1;
        }
    }

    var out: std.ArrayList(FileOwnership) = .empty;
    var owner_files = std.StringHashMap(u32).init(temp);

    var it = files.iterator();
    while (it.next()) |e| {
        var total: u64 = 0;
        var best: u64 = 0;
        var best_email: []const u8 = "";
        var count: u32 = 0;
        var changes: u32 = 0;
        var has_human = false;
        var human_it = e.value_ptr.authors.keyIterator();
        while (human_it.next()) |email| {
            if (!identities.get(email.*).?.is_bot) {
                has_human = true;
                break;
            }
        }
        var ait = e.value_ptr.authors.iterator();
        while (ait.next()) |ae| {
            if (has_human and identities.get(ae.key_ptr.*).?.is_bot) continue;
            total += ae.value_ptr.weight;
            changes += ae.value_ptr.changes;
            count += 1;
            if (ae.value_ptr.weight > best or
                (ae.value_ptr.weight == best and std.mem.order(u8, ae.key_ptr.*, best_email) == .lt))
            {
                best = ae.value_ptr.weight;
                best_email = ae.key_ptr.*;
            }
        }
        const share: f64 = if (total == 0)
            0
        else
            @as(f64, @floatFromInt(best)) / @as(f64, @floatFromInt(total));
        try out.append(result_alloc, .{
            .path = e.key_ptr.*,
            .owner = identities.get(best_email).?.name,
            .owner_share = share,
            .author_count = count,
            .changes = changes,
            .is_silo = share >= silo_share_threshold and changes >= silo_min_changes,
        });
        const og = try owner_files.getOrPut(best_email);
        if (!og.found_existing) og.value_ptr.* = 0;
        og.value_ptr.* += 1;
    }

    std.mem.sort(FileOwnership, out.items, {}, struct {
        fn desc(_: void, x: FileOwnership, y: FileOwnership) bool {
            if (x.changes != y.changes) return x.changes > y.changes;
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.desc);

    var authors: std.ArrayList(AuthorFiles) = .empty;
    var oit = owner_files.iterator();
    while (oit.next()) |e| {
        try authors.append(result_alloc, .{
            .author = identities.get(e.key_ptr.*).?.name,
            .owned_files = e.value_ptr.*,
        });
    }
    std.mem.sort(AuthorFiles, authors.items, {}, struct {
        fn desc(_: void, x: AuthorFiles, y: AuthorFiles) bool {
            if (x.owned_files != y.owned_files) return x.owned_files > y.owned_files;
            return std.mem.order(u8, x.author, y.author) == .lt;
        }
    }.desc);

    const total_files = out.items.len;
    var covered: usize = 0;
    var bus: u32 = 0;
    for (authors.items) |af| {
        if (covered * 2 > total_files) break;
        covered += af.owned_files;
        bus += 1;
    }

    return .{
        .files = try out.toOwnedSlice(result_alloc),
        .bus_factor = bus,
        .top_authors = try authors.toOwnedSlice(result_alloc),
    };
}

// ---- tests ----

fn mkCommit(a: Allocator, email: []const u8, path: []const u8, added: u32) !model.Commit {
    return mkNamedCommit(a, email, email, path, added);
}

fn mkNamedCommit(a: Allocator, name: []const u8, email: []const u8, path: []const u8, added: u32) !model.Commit {
    const changes = try a.alloc(model.FileChange, 1);
    changes[0] = .{ .path = path, .added = added };
    return .{
        .hash = "h",
        .author_name = name,
        .author_email = email,
        .timestamp = 0,
        .changes = changes,
    };
}

test "compute: owner and share from added lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // alice: weight 89+1=90; bob: weight 9+1=10; share = 0.9.
    const commits = [_]model.Commit{
        try mkCommit(a, "alice@x", "f.zig", 89),
        try mkCommit(a, "bob@x", "f.zig", 9),
    };
    const rep = try compute(a, std.testing.allocator, &commits);
    try std.testing.expectEqual(@as(usize, 1), rep.files.len);
    const f = rep.files[0];
    try std.testing.expectEqualStrings("alice@x", f.owner);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9), f.owner_share, 0.0001);
    try std.testing.expectEqual(@as(u32, 2), f.author_count);
    try std.testing.expectEqual(@as(u32, 2), f.changes);
}

test "compute: silo requires high share AND enough changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // solo.zig: only Alice changes it three times, so it is a silo.
    // fresh.zig: only Alice changes it once, which is too few changes for a silo.
    // shared.zig: Alice and Bob each change it three times, so its owner share is too low.
    var commits: std.ArrayList(model.Commit) = .empty;
    try commits.appendSlice(a, &.{
        try mkCommit(a, "alice@x", "solo.zig", 10),
        try mkCommit(a, "alice@x", "solo.zig", 10),
        try mkCommit(a, "alice@x", "solo.zig", 10),
        try mkCommit(a, "alice@x", "fresh.zig", 10),
        try mkCommit(a, "alice@x", "shared.zig", 10),
        try mkCommit(a, "bob@x", "shared.zig", 10),
        try mkCommit(a, "alice@x", "shared.zig", 10),
        try mkCommit(a, "bob@x", "shared.zig", 10),
        try mkCommit(a, "alice@x", "shared.zig", 10),
        try mkCommit(a, "bob@x", "shared.zig", 10),
    });
    const rep = try compute(a, std.testing.allocator, commits.items);
    for (rep.files) |f| {
        if (std.mem.eql(u8, f.path, "solo.zig")) try std.testing.expect(f.is_silo);
        if (std.mem.eql(u8, f.path, "fresh.zig")) try std.testing.expect(!f.is_silo);
        if (std.mem.eql(u8, f.path, "shared.zig")) try std.testing.expect(!f.is_silo);
    }
}

test "compute: bus factor counts owners covering >50% of files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Alice owns three files and Bob and Carol own one each. Alice alone covers a majority.
    const commits = [_]model.Commit{
        try mkCommit(a, "alice@x", "a1.zig", 10),
        try mkCommit(a, "alice@x", "a2.zig", 10),
        try mkCommit(a, "alice@x", "a3.zig", 10),
        try mkCommit(a, "bob@x", "b1.zig", 10),
        try mkCommit(a, "carol@x", "c1.zig", 10),
    };
    const rep = try compute(a, std.testing.allocator, &commits);
    try std.testing.expectEqual(@as(u32, 1), rep.bus_factor);
    try std.testing.expectEqualStrings("alice@x", rep.top_authors[0].author);
    try std.testing.expectEqual(@as(u32, 3), rep.top_authors[0].owned_files);
}

test "compute: contributor ties use author email for deterministic ownership" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const commits = [_]model.Commit{
        try mkNamedCommit(a, "Zeta", "zeta@x", "f.zig", 9),
        try mkNamedCommit(a, "Alpha", "alpha@x", "f.zig", 9),
    };
    const rep = try compute(a, std.testing.allocator, &commits);
    try std.testing.expectEqualStrings("Alpha", rep.files[0].owner);
}

test "compute: reports names while keeping emails as identity keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const commits = [_]model.Commit{
        try mkNamedCommit(a, "Alex One", "one@x", "one.zig", 9),
        try mkNamedCommit(a, "Alex Two", "two@x", "two.zig", 9),
    };
    const rep = try compute(a, std.testing.allocator, &commits);
    try std.testing.expectEqual(@as(u32, 2), rep.bus_factor);
    try std.testing.expectEqualStrings("Alex One", rep.files[0].owner);
    try std.testing.expectEqualStrings("Alex Two", rep.files[1].owner);
}

test "compute: prefers humans over bots but preserves bot-only ownership" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const commits = [_]model.Commit{
        try mkNamedCommit(a, "claude[bot]", "claude[bot]@x", "mixed.zig", 100),
        try mkNamedCommit(a, "claude[bot]", "claude[bot]@x", "mixed.zig", 100),
        try mkNamedCommit(a, "Alice", "alice@x", "mixed.zig", 1),
        try mkNamedCommit(a, "claude[bot]", "claude[bot]@x", "generated.zig", 100),
    };
    const rep = try compute(a, std.testing.allocator, &commits);
    for (rep.files) |file| {
        if (std.mem.eql(u8, file.path, "mixed.zig")) {
            try std.testing.expectEqualStrings("Alice", file.owner);
            try std.testing.expectEqual(@as(u32, 1), file.author_count);
            try std.testing.expectEqual(@as(u32, 1), file.changes);
            try std.testing.expectApproxEqAbs(@as(f64, 1), file.owner_share, 0.0001);
        } else if (std.mem.eql(u8, file.path, "generated.zig")) {
            try std.testing.expectEqualStrings("claude[bot]", file.owner);
            try std.testing.expectEqual(@as(u32, 1), file.author_count);
        }
    }
}
