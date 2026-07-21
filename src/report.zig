const std = @import("std");
const hotspot = @import("hotspot.zig");
const ownership = @import("ownership.zig");
const coupling = @import("coupling.zig");
const structure = @import("structure.zig");
const team = @import("team.zig");
const risk = @import("risk.zig");
const Allocator = std.mem.Allocator;

pub const Insight = struct {
    pub const HistoryScope = enum { all_committed_paths, current_files };

    repo: []const u8,
    history_scope: HistoryScope = .current_files,
    hotspots: []const hotspot.Hotspot,
    ownership: ownership.OwnershipReport,
    coupling: []const coupling.Pair,
    structure: structure.StructureReport,
    team: team.TeamReport,
    risks: []const risk.RiskEntry,
};

fn take(comptime T: type, items: []const T, limit: ?usize) []const T {
    return items[0..@min(limit orelse items.len, items.len)];
}

fn siloCount(files: []const ownership.FileOwnership) usize {
    var count: usize = 0;
    for (files) |file| {
        if (file.is_silo) count += 1;
    }
    return count;
}

fn isTruncated(ins: Insight, limit: ?usize) bool {
    const n = limit orelse return false;
    return ins.risks.len > n or
        ins.hotspots.len > n or
        ins.ownership.files.len > n or
        ins.ownership.top_authors.len > n or
        ins.coupling.len > n or
        ins.structure.long_files.len > n or
        ins.team.dir_owners.len > n or
        ins.team.collaborations.len > n;
}

pub fn renderJson(w: *std.Io.Writer, ins: Insight, limit: ?usize) !void {
    const meta = .{
        .row_limit = limit,
        .complete = !isTruncated(ins, limit),
        .history_scope = ins.history_scope,
        .ownership_weight = ins.ownership.weight,
        .totals = .{
            .risks = ins.risks.len,
            .hotspots = ins.hotspots.len,
            .ownership_files = ins.ownership.files.len,
            .knowledge_silos = siloCount(ins.ownership.files),
            .bus_factor_authors = ins.ownership.bus_factor_authors.len,
            .top_authors = ins.ownership.top_authors.len,
            .coupling = ins.coupling.len,
            .long_files = ins.structure.long_files.len,
            .directory_leads = ins.team.dir_owners.len,
            .collaboration_pairs = ins.team.collaborations.len,
        },
    };
    const result = .{
        .meta = meta,
        .repo = ins.repo,
        .hotspots = take(hotspot.Hotspot, ins.hotspots, limit),
        .ownership = .{
            .files = take(ownership.FileOwnership, ins.ownership.files, limit),
            .bus_factor = ins.ownership.bus_factor,
            .bus_factor_authors = take(ownership.BusFactorAuthor, ins.ownership.bus_factor_authors, limit),
            .top_authors = take(ownership.AuthorFiles, ins.ownership.top_authors, limit),
        },
        .coupling = take(coupling.Pair, ins.coupling, limit),
        .structure = .{
            .included_tracked_files = ins.structure.included_tracked_files,
            .total_files = ins.structure.total_files,
            .total_lines = ins.structure.total_lines,
            .avg_file_lines = ins.structure.avg_file_lines,
            .long_files = take(structure.FileInfo, ins.structure.long_files, limit),
            .long_file_ratio = ins.structure.long_file_ratio,
            .max_depth = ins.structure.max_depth,
            .has_readme = ins.structure.has_readme,
            .has_agent_docs = ins.structure.has_agent_docs,
        },
        .team = .{
            .author_count = ins.team.author_count,
            .active_authors_90d = ins.team.active_authors_90d,
            .dir_owners = take(team.DirOwner, ins.team.dir_owners, limit),
            .collaborations = take(team.Collaboration, ins.team.collaborations, limit),
        },
        .risks = take(risk.RiskEntry, ins.risks, limit),
    };
    try std.json.Stringify.value(result, .{}, w);
    try w.print("\n", .{});
}

fn textTruncation(w: *std.Io.Writer, indent: []const u8, shown: usize, total: usize) !void {
    if (shown < total) {
        try w.print("{s}(showing {d} of {d}; use --all for the complete result)\n", .{ indent, shown, total });
    }
}

pub fn renderText(w: *std.Io.Writer, ins: Insight, limit: ?usize) !void {
    try w.print("Repository Insight: {s}\n", .{ins.repo});
    try w.print("History scope: {s}\n", .{switch (ins.history_scope) {
        .all_committed_paths => "all committed paths",
        .current_files => "current tracked files only",
    }});
    try w.print("Ownership weighting: {s}\n", .{ins.ownership.weight.description()});
    try w.print("==================================================\n", .{});

    try w.print("\n## Relative Risk Priority (hotness x ownership concentration x size)\n", .{});
    const risks = take(risk.RiskEntry, ins.risks, limit);
    for (risks) |r| {
        try w.print("  {d:.2}  {s}  (owner {s} {d:.0}%, {d} lines)\n", .{
            r.risk, r.path, r.owner, r.owner_share * 100, r.lines,
        });
    }
    try textTruncation(w, "  ", risks.len, ins.risks.len);

    try w.print("\n## Hotspots (recency-weighted change frequency)\n", .{});
    const hotspots = take(hotspot.Hotspot, ins.hotspots, limit);
    for (hotspots) |h| {
        try w.print("  {d:.2}  {s}  ({d} changes)\n", .{ h.score, h.path, h.changes });
    }
    try textTruncation(w, "  ", hotspots.len, ins.hotspots.len);

    try w.print("\n## Ownership\n", .{});
    try w.print("  Bus factor: {d}\n", .{ins.ownership.bus_factor});
    if (ins.ownership.bus_factor_authors.len > 0) {
        try w.print("  Bus factor authors:\n", .{});
        const bus_authors = take(ownership.BusFactorAuthor, ins.ownership.bus_factor_authors, limit);
        for (bus_authors) |author| {
            try w.print("    {s}: significant author of {d} files\n", .{ author.author, author.authored_files });
        }
        try textTruncation(w, "    ", bus_authors.len, ins.ownership.bus_factor_authors.len);
    }
    try w.print("  Top owners:\n", .{});
    const top_authors = take(ownership.AuthorFiles, ins.ownership.top_authors, limit);
    for (top_authors) |ta| {
        try w.print("    {s}: primary owner of {d} files\n", .{ ta.author, ta.owned_files });
    }
    try textTruncation(w, "    ", top_authors.len, ins.ownership.top_authors.len);
    try w.print("  Knowledge silos (owner share >= {d:.0}%, >= {d} changes):\n", .{
        ownership.silo_share_threshold * 100, ownership.silo_min_changes,
    });
    var shown: usize = 0;
    const silo_total = siloCount(ins.ownership.files);
    for (ins.ownership.files) |f| {
        if (!f.is_silo) continue;
        if (limit) |n| {
            if (shown == n) break;
        }
        try w.print("    {s}  owner {s} ({d:.0}%, {d} changes)\n", .{
            f.path, f.owner, f.owner_share * 100, f.changes,
        });
        shown += 1;
    }
    if (silo_total == 0) try w.print("    (none)\n", .{});
    try textTruncation(w, "    ", shown, silo_total);

    try w.print("\n## Coupling (files that change together)\n", .{});
    const pairs = take(coupling.Pair, ins.coupling, limit);
    for (pairs) |p| {
        try w.print("  {s} <-> {s}  ({d} co-changes, {d:.0}% mutual confidence)\n", .{
            p.a, p.b, p.co_changes, p.confidence * 100,
        });
    }
    if (ins.coupling.len == 0) try w.print("  (none)\n", .{});
    try textTruncation(w, "  ", pairs.len, ins.coupling.len);

    const s = ins.structure;
    try w.print("\n## Structure\n", .{});
    try w.print("  Analyzed text files: {d} of {d} included tracked files, avg {d:.0} lines, long files (>{d}): {d} ({d:.0}%)\n", .{
        s.total_files,    s.included_tracked_files, s.avg_file_lines, structure.long_file_threshold,
        s.long_files.len, s.long_file_ratio * 100,
    });
    try w.print("  Max dir depth: {d}, README: {s}, agent docs: {s}\n", .{
        s.max_depth,
        if (s.has_readme) "yes" else "no",
        if (s.has_agent_docs) "yes" else "no",
    });
    const long_files = take(structure.FileInfo, s.long_files, limit);
    for (long_files) |f| {
        try w.print("    {d} lines  {s}\n", .{ f.lines, f.path });
    }
    try textTruncation(w, "    ", long_files.len, s.long_files.len);

    const t = ins.team;
    try w.print("\n## Team\n", .{});
    try w.print("  Authors: {d} total, {d} active in last 90 days\n", .{
        t.author_count, t.active_authors_90d,
    });
    try w.print("  Directory leads:\n", .{});
    const dir_owners = take(team.DirOwner, t.dir_owners, limit);
    for (dir_owners) |o| {
        try w.print("    {s}/  {s} ({d:.0}% of {d} commits)\n", .{
            o.dir, o.author, o.share * 100, o.total_commits,
        });
    }
    try textTruncation(w, "    ", dir_owners.len, t.dir_owners.len);
    try w.print("  Collaboration pairs:\n", .{});
    const collaborations = take(team.Collaboration, t.collaborations, limit);
    for (collaborations) |c| {
        try w.print("    {s} <-> {s}: {d} shared files\n", .{ c.a, c.b, c.shared_files });
    }
    if (t.collaborations.len == 0) try w.print("    (none)\n", .{});
    try textTruncation(w, "    ", collaborations.len, t.collaborations.len);
}

fn markdownCell(w: *std.Io.Writer, value: []const u8) !void {
    for (value) |ch| switch (ch) {
        '|', '\\', '`', '*', '_', '[', ']' => try w.print("\\{c}", .{ch}),
        '\n', '\r' => try w.print(" ", .{}),
        else => try w.print("{c}", .{ch}),
    };
}

fn markdownTruncation(w: *std.Io.Writer, shown: usize, total: usize) !void {
    if (shown < total) {
        try w.print("\n_Showing {d} of {d}; use `--all` for the complete result._\n", .{ shown, total });
    }
}

pub fn renderMarkdown(w: *std.Io.Writer, ins: Insight, limit: ?usize) !void {
    try w.print("# Repository Insight\n\nRepository: ", .{});
    try markdownCell(w, ins.repo);
    try w.print("\n\nHistory scope: {s}", .{switch (ins.history_scope) {
        .all_committed_paths => "all committed paths",
        .current_files => "current tracked files only",
    }});
    try w.print("\n\nOwnership weighting: {s}", .{ins.ownership.weight.description()});
    try w.print("\n\n## Relative Risk Priority\n\nHotness x ownership concentration x size, normalized within this repository.\n\n| Score | File | Owner | Share | Lines |\n| ---: | --- | --- | ---: | ---: |\n", .{});
    const risks = take(risk.RiskEntry, ins.risks, limit);
    for (risks) |r| {
        try w.print("| {d:.2} | ", .{r.risk});
        try markdownCell(w, r.path);
        try w.print(" | ", .{});
        try markdownCell(w, r.owner);
        try w.print(" | {d:.0}% | {d} |\n", .{ r.owner_share * 100, r.lines });
    }
    try markdownTruncation(w, risks.len, ins.risks.len);

    try w.print("\n## Hotspots\n\nRecency-weighted change frequency.\n\n| Score | File | Changes |\n| ---: | --- | ---: |\n", .{});
    const hotspots = take(hotspot.Hotspot, ins.hotspots, limit);
    for (hotspots) |h| {
        try w.print("| {d:.2} | ", .{h.score});
        try markdownCell(w, h.path);
        try w.print(" | {d} |\n", .{h.changes});
    }
    try markdownTruncation(w, hotspots.len, ins.hotspots.len);

    try w.print("\n## Ownership\n\nBus factor: **{d}**\n", .{ins.ownership.bus_factor});
    if (ins.ownership.bus_factor_authors.len > 0) {
        try w.print("\n### Bus Factor Authors\n\n| Author | Significant author of |\n| --- | ---: |\n", .{});
        const bus_authors = take(ownership.BusFactorAuthor, ins.ownership.bus_factor_authors, limit);
        for (bus_authors) |author| {
            try w.print("| ", .{});
            try markdownCell(w, author.author);
            try w.print(" | {d} files |\n", .{author.authored_files});
        }
        try markdownTruncation(w, bus_authors.len, ins.ownership.bus_factor_authors.len);
    }
    try w.print("\n### Top Owners\n\n| Author | Primary owner of |\n| --- | ---: |\n", .{});
    const authors = take(ownership.AuthorFiles, ins.ownership.top_authors, limit);
    for (authors) |author| {
        try w.print("| ", .{});
        try markdownCell(w, author.author);
        try w.print(" | {d} files |\n", .{author.owned_files});
    }
    try markdownTruncation(w, authors.len, ins.ownership.top_authors.len);

    try w.print("\n### Knowledge Silos\n\nOwner share >= {d:.0}%, at least {d} changes.\n\n| File | Owner | Share | Changes |\n| --- | --- | ---: | ---: |\n", .{
        ownership.silo_share_threshold * 100, ownership.silo_min_changes,
    });
    var silos_shown: usize = 0;
    const silos_total = siloCount(ins.ownership.files);
    for (ins.ownership.files) |file| {
        if (!file.is_silo) continue;
        if (limit) |n| if (silos_shown == n) break;
        try w.print("| ", .{});
        try markdownCell(w, file.path);
        try w.print(" | ", .{});
        try markdownCell(w, file.owner);
        try w.print(" | {d:.0}% | {d} |\n", .{ file.owner_share * 100, file.changes });
        silos_shown += 1;
    }
    if (silos_total == 0) try w.print("| None | | | |\n", .{});
    try markdownTruncation(w, silos_shown, silos_total);

    try w.print("\n## Coupling\n\nFiles that change together.\n\n| File A | File B | Co-changes | Mutual confidence |\n| --- | --- | ---: | ---: |\n", .{});
    const pairs = take(coupling.Pair, ins.coupling, limit);
    for (pairs) |pair| {
        try w.print("| ", .{});
        try markdownCell(w, pair.a);
        try w.print(" | ", .{});
        try markdownCell(w, pair.b);
        try w.print(" | {d} | {d:.0}% |\n", .{ pair.co_changes, pair.confidence * 100 });
    }
    if (ins.coupling.len == 0) try w.print("| None | | | |\n", .{});
    try markdownTruncation(w, pairs.len, ins.coupling.len);

    const s = ins.structure;
    try w.print("\n## Structure\n\n| Included tracked files | Analyzed text files | Average lines | Long files (>{d}) | Max depth | README | Agent docs |\n| ---: | ---: | ---: | ---: | ---: | --- | --- |\n| {d} | {d} | {d:.0} | {d} ({d:.0}%) | {d} | {s} | {s} |\n", .{
        structure.long_file_threshold, s.included_tracked_files, s.total_files,                     s.avg_file_lines,                      s.long_files.len,
        s.long_file_ratio * 100,       s.max_depth,              if (s.has_readme) "yes" else "no", if (s.has_agent_docs) "yes" else "no",
    });
    const long_files = take(structure.FileInfo, s.long_files, limit);
    if (s.long_files.len > 0) {
        try w.print("\n### Long Files\n\n| Lines | File |\n| ---: | --- |\n", .{});
        for (long_files) |file| {
            try w.print("| {d} | ", .{file.lines});
            try markdownCell(w, file.path);
            try w.print(" |\n", .{});
        }
        try markdownTruncation(w, long_files.len, s.long_files.len);
    }

    const t = ins.team;
    try w.print("\n## Team\n\nAuthors: **{d} total**, **{d} active** in the last 90 days.\n\n### Directory Leads\n\n| Directory | Lead | Share | Commits |\n| --- | --- | ---: | ---: |\n", .{
        t.author_count, t.active_authors_90d,
    });
    const owners = take(team.DirOwner, t.dir_owners, limit);
    for (owners) |owner| {
        try w.print("| ", .{});
        try markdownCell(w, owner.dir);
        try w.print("/ | ", .{});
        try markdownCell(w, owner.author);
        try w.print(" | {d:.0}% | {d} |\n", .{ owner.share * 100, owner.total_commits });
    }
    try markdownTruncation(w, owners.len, t.dir_owners.len);

    try w.print("\n### Collaboration Pairs\n\n| Author A | Author B | Shared files |\n| --- | --- | ---: |\n", .{});
    const collaborations = take(team.Collaboration, t.collaborations, limit);
    for (collaborations) |pair| {
        try w.print("| ", .{});
        try markdownCell(w, pair.a);
        try w.print(" | ", .{});
        try markdownCell(w, pair.b);
        try w.print(" | {d} |\n", .{pair.shared_files});
    }
    if (t.collaborations.len == 0) try w.print("| None | | |\n", .{});
    try markdownTruncation(w, collaborations.len, t.collaborations.len);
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
            .bus_factor_authors = @constCast(&[_]ownership.BusFactorAuthor{
                .{ .author = "alice@x", .authored_files = 6 },
                .{ .author = "bob@x", .authored_files = 4 },
            }),
            .top_authors = @constCast(&[_]ownership.AuthorFiles{
                .{ .author = "alice@x", .owned_files = 3 },
            }),
        },
        .coupling = &.{
            .{ .a = "api.zig", .b = "api_test.zig", .co_changes = 4, .confidence = 1.0 },
        },
        .structure = .{
            .included_tracked_files = 12,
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
    try std.testing.expect(std.mem.indexOf(u8, out, "History scope: current tracked files only") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Ownership weighting: changed lines (logarithmic)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "## Relative Risk Priority") != null);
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

    try renderJson(&aw.writer, sampleInsight(), 10);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\"row_limit\":10") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"complete\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"history_scope\":\"current_files\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"ownership_weight\":\"lines\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"knowledge_silos\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"bus_factor_authors\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"bus_factor\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"bus_factor_authors\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"included_tracked_files\":12") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"risks\":") != null);
}

test "renderJson: limit truncates arrays and reports totals" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try renderJson(&aw.writer, sampleInsight(), 0);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\"complete\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"hotspots\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"hotspots\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"bus_factor_authors\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "hot.zig") == null);
}

test "renderMarkdown: tables and cells are valid markdown" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    var insight = sampleInsight();
    insight.repo = "/tmp/sample|repo";
    insight.history_scope = .current_files;
    insight.ownership.weight = .changes;
    try renderMarkdown(&aw.writer, insight, 10);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "# Repository Insight") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "| Score | File | Owner |") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "sample\\|repo") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "History scope: current tracked files only") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Ownership weighting: change events (one per commit)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "## Team") != null);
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
