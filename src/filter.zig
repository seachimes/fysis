const std = @import("std");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;

/// Generated lockfiles that add noise to change-frequency metrics.
/// Users can include them with `--no-default-excludes`.
pub const default_excludes = [_][]const u8{
    "Cargo.lock",
    "package-lock.json",
    "npm-shrinkwrap.json",
    "yarn.lock",
    "pnpm-lock.yaml",
    "bun.lockb",
    "bun.lock",
    "deno.lock",
    "go.sum",
    "composer.lock",
    "Gemfile.lock",
    "poetry.lock",
    "Pipfile.lock",
    "uv.lock",
    "flake.lock",
    "packages.lock.json",
    "gradle.lockfile",
    "Package.resolved",
};

/// Minimal glob matcher supporting only `*`, which can also match `/`.
pub fn matchGlob(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = t;
            p += 1;
        } else if (p < pattern.len and pattern[p] == text[t]) {
            p += 1;
            t += 1;
        } else if (star) |s| {
            p = s + 1;
            mark += 1;
            t = mark;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Match patterns without `/` against each path component and other patterns against the full path.
pub fn isExcluded(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |pat| {
        if (std.mem.indexOfScalar(u8, pat, '/') != null) {
            if (matchGlob(pat, path)) return true;
            continue;
        }
        var components = std.mem.splitScalar(u8, path, '/');
        while (components.next()) |component| {
            if (matchGlob(pat, component)) return true;
        }
    }
    return false;
}

/// Remove excluded paths from each commit and drop commits with no remaining changes.
pub fn filterCommits(alloc: Allocator, commits: []model.Commit, patterns: []const []const u8) ![]model.Commit {
    if (patterns.len == 0) return commits;
    var filtered: std.ArrayList(model.Commit) = .empty;
    for (commits) |c| {
        var kept: std.ArrayList(model.FileChange) = .empty;
        for (c.changes) |ch| {
            if (!isExcluded(patterns, ch.path)) try kept.append(alloc, ch);
        }
        if (kept.items.len == 0) continue;
        var included = c;
        included.changes = try kept.toOwnedSlice(alloc);
        try filtered.append(alloc, included);
    }
    return filtered.toOwnedSlice(alloc);
}

pub fn filterPaths(alloc: Allocator, paths: []const []const u8, patterns: []const []const u8) ![]const []const u8 {
    if (patterns.len == 0) return paths;
    var kept: std.ArrayList([]const u8) = .empty;
    for (paths) |p| {
        if (!isExcluded(patterns, p)) try kept.append(alloc, p);
    }
    return kept.toOwnedSlice(alloc);
}

/// Keep history changes only for paths currently tracked by Git and drop empty commits.
pub fn filterCommitsToPaths(
    alloc: Allocator,
    commits: []model.Commit,
    paths: []const []const u8,
) ![]model.Commit {
    var current = std.StringHashMap(void).init(alloc);
    for (paths) |path| try current.put(path, {});

    var filtered: std.ArrayList(model.Commit) = .empty;
    for (commits) |commit| {
        var kept: std.ArrayList(model.FileChange) = .empty;
        for (commit.changes) |change| {
            if (current.contains(change.path)) try kept.append(alloc, change);
        }
        if (kept.items.len == 0) continue;
        var included = commit;
        included.changes = try kept.toOwnedSlice(alloc);
        try filtered.append(alloc, included);
    }
    return filtered.toOwnedSlice(alloc);
}

// ---- tests ----

test "matchGlob: literals and stars" {
    try std.testing.expect(matchGlob("Cargo.lock", "Cargo.lock"));
    try std.testing.expect(!matchGlob("Cargo.lock", "Cargo.toml"));
    try std.testing.expect(matchGlob("*.lock", "poetry.lock"));
    try std.testing.expect(!matchGlob("*.lock", "lock.zig"));
    try std.testing.expect(matchGlob("CHANGELOG*", "CHANGELOG.md"));
    try std.testing.expect(matchGlob("*test*", "src/a_test_b.zig"));
    try std.testing.expect(matchGlob("*", "anything/at/all"));
    try std.testing.expect(!matchGlob("", "x"));
    try std.testing.expect(matchGlob("", ""));
}

test "isExcluded: path component rule vs full path rule" {
    const pats = [_][]const u8{ "Cargo.lock", ".agents", "dist/*", "*.min.js" };
    // Patterns without '/' apply to path components at any depth.
    try std.testing.expect(isExcluded(&pats, "sub/dir/Cargo.lock"));
    try std.testing.expect(isExcluded(&pats, "Cargo.lock"));
    try std.testing.expect(!isExcluded(&pats, "src/Cargo.lock.bak"));
    try std.testing.expect(isExcluded(&pats, ".agents/skills/review.md"));
    try std.testing.expect(isExcluded(&pats, "nested/.agents/config.json"));
    try std.testing.expect(!isExcluded(&pats, ".agents.md"));
    // Patterns with '/' apply to the full path.
    try std.testing.expect(isExcluded(&pats, "dist/app.js"));
    try std.testing.expect(!isExcluded(&pats, "src/dist.js"));
    try std.testing.expect(isExcluded(&pats, "vendor/lib.min.js"));
}

test "default excludes catch nested lockfiles" {
    try std.testing.expect(isExcluded(&default_excludes, "backend/Cargo.lock"));
    try std.testing.expect(isExcluded(&default_excludes, "frontend/pnpm-lock.yaml"));
    try std.testing.expect(!isExcluded(&default_excludes, "src/main.zig"));
}

test "filterCommits drops excluded changes and empty commits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const changes = try a.alloc(model.FileChange, 2);
    changes[0] = .{ .path = "src/main.zig", .added = 5 };
    changes[1] = .{ .path = "Cargo.lock", .added = 500 };
    var commits = try a.alloc(model.Commit, 2);
    commits[0] = .{ .hash = "h", .author_name = "A", .author_email = "a@x", .timestamp = 0, .changes = changes };
    commits[1] = .{
        .hash = "lock-only",
        .author_name = "B",
        .author_email = "b@x",
        .timestamp = 1,
        .changes = &.{.{ .path = "Cargo.lock", .added = 100 }},
    };

    const pats = [_][]const u8{"Cargo.lock"};
    const out = try filterCommits(a, commits, &pats);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqualStrings("h", out[0].hash);
    try std.testing.expectEqual(@as(usize, 1), out[0].changes.len);
    try std.testing.expectEqualStrings("src/main.zig", out[0].changes[0].path);
}

test "filterPaths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const paths = [_][]const u8{ "src/main.zig", "yarn.lock", "web/yarn.lock" };
    const pats = [_][]const u8{"yarn.lock"};
    const out = try filterPaths(a, &paths, &pats);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqualStrings("src/main.zig", out[0]);
}

test "filterCommitsToPaths removes deleted paths and empty commits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var commits = try a.alloc(model.Commit, 2);
    commits[0] = .{
        .hash = "mixed",
        .author_name = "A",
        .author_email = "a@x",
        .timestamp = 0,
        .changes = &.{
            .{ .path = "src/current.zig", .added = 1 },
            .{ .path = "src/deleted.zig", .added = 1 },
        },
    };
    commits[1] = .{
        .hash = "deleted-only",
        .author_name = "B",
        .author_email = "b@x",
        .timestamp = 1,
        .changes = &.{.{ .path = "old.zig", .added = 1 }},
    };

    const out = try filterCommitsToPaths(a, commits, &.{"src/current.zig"});
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqualStrings("mixed", out[0].hash);
    try std.testing.expectEqual(@as(usize, 1), out[0].changes.len);
    try std.testing.expectEqualStrings("src/current.zig", out[0].changes[0].path);
}
