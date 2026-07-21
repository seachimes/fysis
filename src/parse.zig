const std = @import("std");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;

/// Normalize git numstat rename notation to the new path.
///   "src/{old => new}/f.zig" -> "src/new/f.zig"
///   "old.zig => new.zig"     -> "new.zig"
///   "src/{ => sub}/f.zig"    -> "src/sub/f.zig"
///   "src/{old => }/f.zig"    -> "src/f.zig"
/// Return non-rename paths as the original slice without allocating.
pub fn normalizeRename(alloc: Allocator, path: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, path, '{')) |open| {
        const close = std.mem.indexOfScalarPos(u8, path, open, '}') orelse return path;
        const inner = path[open + 1 .. close];
        const arrow = std.mem.indexOf(u8, inner, " => ") orelse return path;
        const new_part = inner[arrow + 4 ..];
        const prefix = path[0..open];
        const suffix = path[close + 1 ..];

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(alloc, prefix);
        try out.appendSlice(alloc, new_part);
        try out.appendSlice(alloc, suffix);
        var result: []u8 = try out.toOwnedSlice(alloc);
        // An empty new_part produces "src//f.zig", so collapse the doubled slash.
        if (std.mem.indexOf(u8, result, "//")) |i| {
            std.mem.copyForwards(u8, result[i..], result[i + 1 ..]);
            result = result[0 .. result.len - 1];
        }
        return result;
    }
    if (std.mem.indexOf(u8, path, " => ")) |arrow| {
        return path[arrow + 4 ..];
    }
    return path;
}

pub fn parseLog(alloc: Allocator, raw: []const u8, ownership_weight: model.OwnershipWeight) ![]model.Commit {
    var commits: std.ArrayList(model.Commit) = .empty;
    var changes: std.ArrayList(model.FileChange) = .empty;
    var cur: ?model.Commit = null;

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line0| {
        const line = std.mem.trimEnd(u8, line0, "\r");
        if (line.len == 0) continue;

        if (line[0] == 0x01) {
            if (cur) |c| {
                var done = c;
                done.changes = try changes.toOwnedSlice(alloc);
                done.original_change_count = done.changes.len;
                try commits.append(alloc, done);
            }
            var fields = std.mem.splitScalar(u8, line[1..], 0x02);
            const hash = fields.next() orelse return error.BadHeader;
            const name = fields.next() orelse return error.BadHeader;
            const email = fields.next() orelse return error.BadHeader;
            const ts_str = fields.next() orelse return error.BadHeader;
            cur = .{
                .hash = hash,
                .author_name = name,
                .author_email = email,
                .timestamp = try std.fmt.parseInt(i64, ts_str, 10),
                .changes = &.{},
            };
            continue;
        }
        if (cur == null) continue; // Ignore unrelated lines before the first header.

        var added: u32 = 0;
        var deleted: u32 = 0;
        const path_raw = switch (ownership_weight) {
            .churn => path: {
                var cols = std.mem.splitScalar(u8, line, '\t');
                const added_s = cols.next() orelse continue;
                const deleted_s = cols.next() orelse continue;
                const path = cols.rest();
                // Binary files use "-" in numstat.
                added = std.fmt.parseInt(u32, added_s, 10) catch 0;
                deleted = std.fmt.parseInt(u32, deleted_s, 10) catch 0;
                break :path path;
            },
            .changes => line,
        };
        if (path_raw.len == 0) continue;
        try changes.append(alloc, .{
            .path = try normalizeRename(alloc, path_raw),
            .added = added,
            .deleted = deleted,
        });
    }
    if (cur) |c| {
        var done = c;
        done.changes = try changes.toOwnedSlice(alloc);
        done.original_change_count = done.changes.len;
        try commits.append(alloc, done);
    }
    return commits.toOwnedSlice(alloc);
}

// ---- tests ----

fn testArena() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(std.testing.allocator);
}

test "parseLog: single commit with two files" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    const raw = "\x01abc123\x02Alice\x02alice@example.com\x021700000000\n" ++
        "10\t2\tsrc/main.zig\n" ++
        "5\t0\tREADME.md\n";
    const commits = try parseLog(a, raw, .churn);
    try std.testing.expectEqual(@as(usize, 1), commits.len);
    try std.testing.expectEqualStrings("abc123", commits[0].hash);
    try std.testing.expectEqualStrings("Alice", commits[0].author_name);
    try std.testing.expectEqualStrings("alice@example.com", commits[0].author_email);
    try std.testing.expectEqual(@as(i64, 1700000000), commits[0].timestamp);
    try std.testing.expectEqual(@as(usize, 2), commits[0].changes.len);
    try std.testing.expectEqualStrings("src/main.zig", commits[0].changes[0].path);
    try std.testing.expectEqual(@as(u32, 10), commits[0].changes[0].added);
    try std.testing.expectEqual(@as(u32, 2), commits[0].changes[0].deleted);
    try std.testing.expectEqual(@as(usize, 2), commits[0].original_change_count);
}

test "parseLog: multiple commits and blank separators" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    const raw = "\x01c1\x02A\x02a@x\x02100\n" ++
        "1\t1\tf1\n" ++
        "\n" ++
        "\x01c2\x02B\x02b@x\x02200\n" ++
        "2\t0\tf2\n";
    const commits = try parseLog(a, raw, .churn);
    try std.testing.expectEqual(@as(usize, 2), commits.len);
    try std.testing.expectEqualStrings("c2", commits[1].hash);
    try std.testing.expectEqual(@as(usize, 1), commits[1].changes.len);
}

test "parseLog: binary file numstat is kept with zero counts" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    const raw = "\x01c1\x02A\x02a@x\x02100\n" ++
        "-\t-\tassets/logo.png\n";
    const commits = try parseLog(a, raw, .churn);
    try std.testing.expectEqual(@as(usize, 1), commits[0].changes.len);
    try std.testing.expectEqualStrings("assets/logo.png", commits[0].changes[0].path);
    try std.testing.expectEqual(@as(u32, 0), commits[0].changes[0].added);
}

test "normalizeRename: all forms" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings("src/new/f.zig", try normalizeRename(a, "src/{old => new}/f.zig"));
    try std.testing.expectEqualStrings("new.zig", try normalizeRename(a, "old.zig => new.zig"));
    try std.testing.expectEqualStrings("src/sub/f.zig", try normalizeRename(a, "src/{ => sub}/f.zig"));
    try std.testing.expectEqualStrings("src/f.zig", try normalizeRename(a, "src/{old => }/f.zig"));
    try std.testing.expectEqualStrings("plain/path.zig", try normalizeRename(a, "plain/path.zig"));
}

test "parseLog: rename numstat line is normalized" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();

    const raw = "\x01c1\x02A\x02a@x\x02100\n" ++
        "3\t3\tsrc/{util => core}/mem.zig\n";
    const commits = try parseLog(a, raw, .churn);
    try std.testing.expectEqualStrings("src/core/mem.zig", commits[0].changes[0].path);
}

test "parseLog: change weighting parses paths without line counts" {
    var arena = testArena();
    defer arena.deinit();

    const raw = "\x01c1\x02A\x02a@x\x02100\n" ++
        "src/main.zig\n" ++
        "src/{old => new}/util.zig\n";
    const commits = try parseLog(arena.allocator(), raw, .changes);
    try std.testing.expectEqual(@as(usize, 2), commits[0].changes.len);
    try std.testing.expectEqualStrings("src/main.zig", commits[0].changes[0].path);
    try std.testing.expectEqualStrings("src/new/util.zig", commits[0].changes[1].path);
    try std.testing.expectEqual(@as(u32, 0), commits[0].changes[0].added);
    try std.testing.expectEqual(@as(u32, 0), commits[0].changes[0].deleted);
}
