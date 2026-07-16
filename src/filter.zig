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

pub const CommitFilter = struct {
    excludes: []const []const u8 = &.{},
    current_paths: ?[]const []const u8 = null,
};

/// Filter commit changes in one pass and drop commits with no remaining paths.
pub fn filterCommits(
    result_alloc: Allocator,
    temp_alloc: Allocator,
    commits: []model.Commit,
    options: CommitFilter,
) ![]model.Commit {
    var temp_state = std.heap.ArenaAllocator.init(temp_alloc);
    defer temp_state.deinit();
    const temp = temp_state.allocator();
    var current = std.StringHashMap(void).init(temp);
    if (options.current_paths) |paths| {
        for (paths) |path| try current.put(path, {});
    }

    var filtered: std.ArrayList(model.Commit) = .empty;
    for (commits) |commit| {
        if (commit.changes.len == 0) continue;
        const first_removed = for (commit.changes, 0..) |change, i| {
            if (isExcluded(options.excludes, change.path) or
                (options.current_paths != null and !current.contains(change.path))) break i;
        } else null;

        if (first_removed == null) {
            try filtered.append(result_alloc, commit);
            continue;
        }

        var kept: std.ArrayList(model.FileChange) = .empty;
        try kept.appendSlice(result_alloc, commit.changes[0..first_removed.?]);
        for (commit.changes[first_removed.? + 1 ..]) |change| {
            if (isExcluded(options.excludes, change.path)) continue;
            if (options.current_paths != null and !current.contains(change.path)) continue;
            try kept.append(result_alloc, change);
        }
        if (kept.items.len == 0) continue;
        var included = commit;
        included.changes = try kept.toOwnedSlice(result_alloc);
        try filtered.append(result_alloc, included);
    }
    return filtered.toOwnedSlice(result_alloc);
}

pub fn filterPaths(alloc: Allocator, paths: []const []const u8, patterns: []const []const u8) ![]const []const u8 {
    if (patterns.len == 0) return paths;
    var kept: std.ArrayList([]const u8) = .empty;
    for (paths) |p| {
        if (!isExcluded(patterns, p)) try kept.append(alloc, p);
    }
    return kept.toOwnedSlice(alloc);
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
    var commits = try a.alloc(model.Commit, 3);
    commits[0] = .{ .hash = "h", .author_name = "A", .author_email = "a@x", .timestamp = 0, .changes = changes };
    commits[0].original_change_count = 42;
    commits[1] = .{
        .hash = "lock-only",
        .author_name = "B",
        .author_email = "b@x",
        .timestamp = 1,
        .changes = &.{.{ .path = "Cargo.lock", .added = 100 }},
    };
    commits[2] = .{
        .hash = "empty",
        .author_name = "C",
        .author_email = "c@x",
        .timestamp = 2,
        .changes = &.{},
    };

    const pats = [_][]const u8{"Cargo.lock"};
    const out = try filterCommits(a, std.testing.allocator, commits, .{ .excludes = &pats });
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqualStrings("h", out[0].hash);
    try std.testing.expectEqual(@as(usize, 42), out[0].original_change_count);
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

test "filterCommits removes deleted paths and empty commits" {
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

    const out = try filterCommits(a, std.testing.allocator, commits, .{ .current_paths = &.{"src/current.zig"} });
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqualStrings("mixed", out[0].hash);
    try std.testing.expectEqual(@as(usize, 1), out[0].changes.len);
    try std.testing.expectEqualStrings("src/current.zig", out[0].changes[0].path);
}

test "filterCommits drops empty commits without path filters" {
    const commits = [_]model.Commit{.{
        .hash = "empty",
        .author_name = "A",
        .author_email = "a@x",
        .timestamp = 0,
        .changes = &.{},
    }};
    const out = try filterCommits(std.testing.allocator, std.testing.allocator, @constCast(&commits), .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(@as(usize, 0), out.len);
}
