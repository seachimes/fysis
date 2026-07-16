const std = @import("std");
const hotspot = @import("hotspot.zig");
const ownership = @import("ownership.zig");
const coupling = @import("coupling.zig");
const structure = @import("structure.zig");
const team = @import("team.zig");
const risk = @import("risk.zig");
const Allocator = std.mem.Allocator;

pub const Insight = struct {
    repo: []const u8,
    hotspots: []const hotspot.Hotspot,
    ownership: ownership.OwnershipReport,
    coupling: []const coupling.Pair,
    structure: structure.StructureReport,
    team: team.TeamReport,
    risks: []const risk.RiskEntry,
};

pub fn renderJson(w: *std.Io.Writer, ins: Insight) !void {
    try std.json.Stringify.value(ins, .{}, w);
    try w.print("\n", .{});
}

pub fn renderText(w: *std.Io.Writer, ins: Insight, top: usize) !void {
    try w.print("Repository Insight: {s}\n", .{ins.repo});
    try w.print("==================================================\n", .{});

    try w.print("\n## Risk (hotness x ownership concentration x size)\n", .{});
    for (ins.risks[0..@min(top, ins.risks.len)]) |r| {
        try w.print("  {d:.2}  {s}  (owner {s} {d:.0}%, {d} lines)\n", .{
            r.risk, r.path, r.owner, r.owner_share * 100, r.lines,
        });
    }

    try w.print("\n## Hotspots (recency-weighted change frequency)\n", .{});
    for (ins.hotspots[0..@min(top, ins.hotspots.len)]) |h| {
        try w.print("  {d:.2}  {s}  ({d} changes)\n", .{ h.score, h.path, h.changes });
    }

    try w.print("\n## Ownership\n", .{});
    try w.print("  Bus factor: {d}\n", .{ins.ownership.bus_factor});
    try w.print("  Top owners:\n", .{});
    for (ins.ownership.top_authors[0..@min(top, ins.ownership.top_authors.len)]) |ta| {
        try w.print("    {s}: primary owner of {d} files\n", .{ ta.author, ta.owned_files });
    }
    try w.print("  Knowledge silos (owner share >= {d:.0}%, >= {d} changes):\n", .{
        ownership.silo_share_threshold * 100, ownership.silo_min_changes,
    });
    var shown: usize = 0;
    for (ins.ownership.files) |f| {
        if (!f.is_silo) continue;
        if (shown == top) break;
        try w.print("    {s}  owner {s} ({d:.0}%, {d} changes)\n", .{
            f.path, f.owner, f.owner_share * 100, f.changes,
        });
        shown += 1;
    }
    if (shown == 0 and top > 0) try w.print("    (none)\n", .{});

    try w.print("\n## Coupling (files that change together)\n", .{});
    for (ins.coupling[0..@min(top, ins.coupling.len)]) |p| {
        try w.print("  {s} <-> {s}  ({d} co-changes, {d:.0}% confidence)\n", .{
            p.a, p.b, p.co_changes, p.confidence * 100,
        });
    }
    if (ins.coupling.len == 0) try w.print("  (none)\n", .{});

    const s = ins.structure;
    try w.print("\n## Structure\n", .{});
    try w.print("  Files: {d}, avg {d:.0} lines, long files (>{d}): {d} ({d:.0}%)\n", .{
        s.total_files,    s.avg_file_lines,        structure.long_file_threshold,
        s.long_files.len, s.long_file_ratio * 100,
    });
    try w.print("  Max dir depth: {d}, README: {s}, agent docs: {s}\n", .{
        s.max_depth,
        if (s.has_readme) "yes" else "no",
        if (s.has_agent_docs) "yes" else "no",
    });
    for (s.long_files[0..@min(top, s.long_files.len)]) |f| {
        try w.print("    {d} lines  {s}\n", .{ f.lines, f.path });
    }

    const t = ins.team;
    try w.print("\n## Team\n", .{});
    try w.print("  Authors: {d} total, {d} active in last 90 days\n", .{
        t.author_count, t.active_authors_90d,
    });
    try w.print("  Directory leads:\n", .{});
    for (t.dir_owners[0..@min(top, t.dir_owners.len)]) |o| {
        try w.print("    {s}/  {s} ({d:.0}% of {d} commits)\n", .{
            o.dir, o.author, o.share * 100, o.total_commits,
        });
    }
    try w.print("  Collaboration pairs:\n", .{});
    for (t.collaborations[0..@min(top, t.collaborations.len)]) |c| {
        try w.print("    {s} <-> {s}: {d} shared files\n", .{ c.a, c.b, c.shared_files });
    }
    if (t.collaborations.len == 0) try w.print("    (none)\n", .{});
}

// ---- tests ----

fn sampleInsight() Insight {
    return .{
        .repo = "/tmp/sample",
        .hotspots = &.{
            .{ .path = "hot.zig", .score = 2.5, .changes = 7, .last_touch = 0 },
        },
        .ownership = .{
            .files = @constCast(&[_]ownership.FileOwnership{
                .{ .path = "solo.zig", .owner = "alice@x", .owner_share = 0.9, .author_count = 2, .changes = 5, .is_silo = true },
            }),
            .bus_factor = 2,
            .top_authors = @constCast(&[_]ownership.AuthorFiles{
                .{ .author = "alice@x", .owned_files = 3 },
            }),
        },
        .coupling = &.{
            .{ .a = "api.zig", .b = "api_test.zig", .co_changes = 4, .confidence = 1.0 },
        },
        .structure = .{
            .total_files = 10,
            .total_lines = 1500,
            .avg_file_lines = 150,
            .long_files = &.{},
            .long_file_ratio = 0,
            .max_depth = 3,
            .has_readme = true,
            .has_agent_docs = false,
        },
        .team = .{
            .author_count = 3,
            .active_authors_90d = 2,
            .dir_owners = @constCast(&[_]team.DirOwner{
                .{ .dir = "src", .author = "alice@x", .commits = 12, .total_commits = 15, .share = 0.8 },
            }),
            .collaborations = @constCast(&[_]team.Collaboration{
                .{ .a = "alice@x", .b = "bob@x", .shared_files = 4 },
            }),
        },
        .risks = &.{
            .{ .path = "hot.zig", .risk = 0.87, .hotspot_score = 2.5, .owner = "alice@x", .owner_share = 0.9, .lines = 600 },
        },
    };
}

test "renderText: all sections present" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try renderText(&aw.writer, sampleInsight(), 10);
    const out = aw.written();

    try std.testing.expect(std.mem.indexOf(u8, out, "Repository Insight") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "## Risk") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ownership concentration") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "hot.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Bus factor: 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "solo.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "## Coupling") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "## Structure") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "AI readability") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "## Team") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "80% of 15 commits") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "alice@x") != null);
}

test "renderJson: valid json with expected keys" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try renderJson(&aw.writer, sampleInsight());
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\"bus_factor\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"risks\":") != null);
}

test "renderText: top limits every variable-length section" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try renderText(&aw.writer, sampleInsight(), 0);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "hot.zig") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "solo.zig") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "api.zig") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "src/") == null);
}
