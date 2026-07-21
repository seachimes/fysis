const std = @import("std");
const author_identity = @import("identity.zig");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;

pub const silo_share_threshold: f64 = 0.75;
pub const silo_min_changes: u32 = 3;
const doa_normalized_threshold: f64 = 0.75;
const doa_absolute_threshold: f64 = 3.293;

fn contributionWeight(change: model.FileChange, ownership_weight: model.OwnershipWeight) f64 {
    return switch (ownership_weight) {
        .lines => weight: {
            const churn = @as(f64, @floatFromInt(@as(u64, change.added) + change.deleted));
            break :weight 1.0 + std.math.log2(1.0 + churn);
        },
        .changes => 1.0,
    };
}

// Degree of Authorship coefficients and thresholds from Avelino et al. (ICPC 2016).
fn degreeOfAuthorship(first_author: bool, deliveries: u32, acceptances: u32) f64 {
    const first_weight: f64 = if (first_author) 1.098 else 0.0;
    return 3.293 +
        first_weight +
        0.164 * @as(f64, @floatFromInt(deliveries)) -
        0.321 * @log(1.0 + @as(f64, @floatFromInt(acceptances)));
}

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

pub const BusFactorAuthor = struct {
    author: []const u8,
    authored_files: u32,
};

pub const OwnershipReport = struct {
    weight: model.OwnershipWeight = .lines,
    files: []FileOwnership,
    /// Human authors whose loss drops DOA file coverage below 50%.
    bus_factor: u32,
    bus_factor_authors: []BusFactorAuthor,
    top_authors: []AuthorFiles,
};

pub fn compute(
    result_alloc: Allocator,
    temp_alloc: Allocator,
    commits: []const model.Commit,
    ownership_weight: model.OwnershipWeight,
) !OwnershipReport {
    var temp_state = std.heap.ArenaAllocator.init(temp_alloc);
    defer temp_state.deinit();
    const temp = temp_state.allocator();

    const AuthorIdentity = struct {
        name: []const u8,
        last_touch: i64,
        is_bot: bool,
    };
    const Contribution = struct {
        weight: f64,
        changes: u32,
        oldest_order: usize,
    };
    const FileAcc = struct {
        authors: std.StringHashMap(Contribution),
    };
    var files = std.StringHashMap(FileAcc).init(temp);
    var identities = std.StringHashMap(AuthorIdentity).init(temp);

    for (commits, 0..) |c, order| {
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
            if (!ag.found_existing) ag.value_ptr.* = .{ .weight = 0, .changes = 0, .oldest_order = order };
            ag.value_ptr.weight += contributionWeight(ch, ownership_weight);
            ag.value_ptr.changes += 1;
            ag.value_ptr.oldest_order = order;
        }
    }

    var out: std.ArrayList(FileOwnership) = .empty;
    var owner_files = std.StringHashMap(u32).init(temp);
    var knowledge_files: std.ArrayList(std.StringHashMap(void)) = .empty;
    var authored_files = std.StringHashMap(u32).init(temp);

    var it = files.iterator();
    while (it.next()) |e| {
        var total: f64 = 0;
        var best: f64 = 0;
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
            best / total;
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

        // Estimate maintainable knowledge using the empirically validated DOA model.
        if (has_human) {
            var total_deliveries: u32 = 0;
            var first_email: []const u8 = "";
            var oldest_order: usize = 0;
            var eligible_it = e.value_ptr.authors.iterator();
            while (eligible_it.next()) |ae| {
                if (identities.get(ae.key_ptr.*).?.is_bot) continue;
                total_deliveries += ae.value_ptr.changes;
                if (first_email.len == 0 or ae.value_ptr.oldest_order > oldest_order) {
                    first_email = ae.key_ptr.*;
                    oldest_order = ae.value_ptr.oldest_order;
                }
            }

            var doa_values = std.StringHashMap(f64).init(temp);
            var max_doa: f64 = 0;
            var doa_it = e.value_ptr.authors.iterator();
            while (doa_it.next()) |ae| {
                if (identities.get(ae.key_ptr.*).?.is_bot) continue;
                const doa = degreeOfAuthorship(
                    std.mem.eql(u8, ae.key_ptr.*, first_email),
                    ae.value_ptr.changes,
                    total_deliveries - ae.value_ptr.changes,
                );
                try doa_values.put(ae.key_ptr.*, doa);
                if (doa > max_doa) max_doa = doa;
            }

            var file_authors = std.StringHashMap(void).init(temp);
            var values_it = doa_values.iterator();
            while (values_it.next()) |doa_entry| {
                const doa = doa_entry.value_ptr.*;
                if (doa < doa_absolute_threshold or doa / max_doa <= doa_normalized_threshold) continue;
                try file_authors.put(doa_entry.key_ptr.*, {});
                const authored = try authored_files.getOrPut(doa_entry.key_ptr.*);
                if (!authored.found_existing) authored.value_ptr.* = 0;
                authored.value_ptr.* += 1;
            }
            try knowledge_files.append(temp, file_authors);
        }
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

    var bus: u32 = 0;
    var bus_authors: std.ArrayList(BusFactorAuthor) = .empty;
    var removed = std.StringHashMap(void).init(temp);
    while (knowledge_files.items.len > 0) {
        var covered: usize = 0;
        for (knowledge_files.items) |file_authors| {
            var author_it = file_authors.keyIterator();
            while (author_it.next()) |email| {
                if (!removed.contains(email.*)) {
                    covered += 1;
                    break;
                }
            }
        }
        if (covered * 2 < knowledge_files.items.len) break;

        var top_email: []const u8 = "";
        var top_files: u32 = 0;
        var authored_it = authored_files.iterator();
        while (authored_it.next()) |entry| {
            const email = entry.key_ptr.*;
            if (removed.contains(email)) continue;
            if (entry.value_ptr.* > top_files or
                (entry.value_ptr.* == top_files and std.mem.order(u8, email, top_email) == .lt))
            {
                top_email = email;
                top_files = entry.value_ptr.*;
            }
        }
        if (top_email.len == 0) break;
        try removed.put(top_email, {});
        try bus_authors.append(result_alloc, .{
            .author = identities.get(top_email).?.name,
            .authored_files = top_files,
        });
        bus += 1;
    }

    return .{
        .weight = ownership_weight,
        .files = try out.toOwnedSlice(result_alloc),
        .bus_factor = bus,
        .bus_factor_authors = try bus_authors.toOwnedSlice(result_alloc),
        .top_authors = try authors.toOwnedSlice(result_alloc),
    };
}

// ---- tests ----

fn mkCommit(a: Allocator, email: []const u8, path: []const u8, added: u32) !model.Commit {
    return mkNamedCommit(a, email, email, path, added);
}

fn mkNamedCommit(a: Allocator, name: []const u8, email: []const u8, path: []const u8, added: u32) !model.Commit {
    return mkChurnCommit(a, name, email, path, added, 0);
}

fn mkChurnCommit(a: Allocator, name: []const u8, email: []const u8, path: []const u8, added: u32, deleted: u32) !model.Commit {
    const changes = try a.alloc(model.FileChange, 1);
    changes[0] = .{ .path = path, .added = added, .deleted = deleted };
    return .{
        .hash = "h",
        .author_name = name,
        .author_email = email,
        .timestamp = 0,
        .changes = changes,
    };
}

test "compute: owner share uses logarithmic added and deleted churn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // alice: 1+log2(64)=7; bob: 1+log2(16)=5; share = 7/12.
    const commits = [_]model.Commit{
        try mkChurnCommit(a, "Alice", "alice@x", "f.zig", 63, 0),
        try mkChurnCommit(a, "Bob", "bob@x", "f.zig", 0, 15),
    };
    const rep = try compute(a, std.testing.allocator, &commits, .lines);
    try std.testing.expectEqual(@as(usize, 1), rep.files.len);
    const f = rep.files[0];
    try std.testing.expectEqualStrings("Alice", f.owner);
    try std.testing.expectApproxEqAbs(@as(f64, 7.0 / 12.0), f.owner_share, 0.0001);
    try std.testing.expectEqual(@as(u32, 2), f.author_count);
    try std.testing.expectEqual(@as(u32, 2), f.changes);
}

test "compute: change weighting favors repeated touches over line volume" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const commits = [_]model.Commit{
        try mkChurnCommit(alloc, "Builder", "builder@example.com", "src/core.zig", 63, 0),
        try mkChurnCommit(alloc, "Maintainer", "maintainer@example.com", "src/core.zig", 1, 0),
        try mkChurnCommit(alloc, "Maintainer", "maintainer@example.com", "src/core.zig", 1, 0),
    };
    const lines = try compute(alloc, std.testing.allocator, &commits, .lines);
    const changes = try compute(alloc, std.testing.allocator, &commits, .changes);

    try std.testing.expectEqualStrings("Builder", lines.files[0].owner);
    try std.testing.expectEqualStrings("Maintainer", changes.files[0].owner);
    try std.testing.expectEqual(model.OwnershipWeight.lines, lines.weight);
    try std.testing.expectEqual(model.OwnershipWeight.changes, changes.weight);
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
    const rep = try compute(a, std.testing.allocator, commits.items, .lines);
    for (rep.files) |f| {
        if (std.mem.eql(u8, f.path, "solo.zig")) try std.testing.expect(f.is_silo);
        if (std.mem.eql(u8, f.path, "fresh.zig")) try std.testing.expect(!f.is_silo);
        if (std.mem.eql(u8, f.path, "shared.zig")) try std.testing.expect(!f.is_silo);
    }
}

test "compute: bus factor removes authors until knowledge coverage drops below half" {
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
    const rep = try compute(a, std.testing.allocator, &commits, .lines);
    try std.testing.expectEqual(@as(u32, 1), rep.bus_factor);
    try std.testing.expectEqualStrings("alice@x", rep.top_authors[0].author);
    try std.testing.expectEqual(@as(u32, 3), rep.top_authors[0].owned_files);
}

test "compute: bus factor accounts for shared file knowledge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var commits: std.ArrayList(model.Commit) = .empty;
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        try commits.append(a, try mkCommit(a, "alice@x", "shared.zig", 1));
        try commits.append(a, try mkCommit(a, "bob@x", "shared.zig", 1));
    }

    const rep = try compute(a, std.testing.allocator, commits.items, .lines);
    try std.testing.expectEqual(@as(u32, 2), rep.bus_factor);
    try std.testing.expectEqual(@as(usize, 2), rep.bus_factor_authors.len);
    try std.testing.expectEqualStrings("alice@x", rep.bus_factor_authors[0].author);
    try std.testing.expectEqualStrings("bob@x", rep.bus_factor_authors[1].author);
    try std.testing.expectEqual(@as(u32, 1), rep.bus_factor_authors[0].authored_files);
}

test "compute: contributor ties use author email for deterministic ownership" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const commits = [_]model.Commit{
        try mkNamedCommit(a, "Zeta", "zeta@x", "f.zig", 9),
        try mkNamedCommit(a, "Alpha", "alpha@x", "f.zig", 9),
    };
    const rep = try compute(a, std.testing.allocator, &commits, .lines);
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
    const rep = try compute(a, std.testing.allocator, &commits, .lines);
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
    const rep = try compute(a, std.testing.allocator, &commits, .lines);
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
