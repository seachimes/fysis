const std = @import("std");
const parse = @import("parse.zig");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Commit header: \x01<hash>\x02<author name>\x02<email>\x02<unix ts>
const log_format = "--pretty=format:\x01%H\x02%an\x02%ae\x02%at";

pub fn readLog(
    gpa: Allocator,
    io: Io,
    repo_path: []const u8,
    since: ?[]const u8,
    ownership_weight: model.OwnershipWeight,
) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    // Keep non-ASCII path bytes intact. Otherwise Git's default C quoting turns
    // e.g. `nested/日本語.md` into `"nested/\343..."`, and consumers can mistake
    // the opening quote for part of the top-level directory name.
    const changes_format = switch (ownership_weight) {
        .lines => "--numstat",
        .changes => "--name-only",
    };
    try argv.appendSlice(gpa, &.{ "git", "-c", "core.quotePath=false", "log", changes_format, "--no-merges", log_format });
    var since_buf: ?[]u8 = null;
    defer if (since_buf) |s| gpa.free(s);
    if (since) |s| {
        since_buf = try std.fmt.allocPrint(gpa, "--since={s}", .{s});
        try argv.append(gpa, since_buf.?);
    }
    return runGit(gpa, io, repo_path, argv.items);
}

pub fn listFiles(gpa: Allocator, io: Io, repo_path: []const u8) ![]u8 {
    return runGit(gpa, io, repo_path, &.{ "git", "-c", "core.quotePath=false", "ls-files" });
}

/// Absolute path returned by `git rev-parse --show-toplevel`, without its trailing newline.
pub fn toplevel(gpa: Allocator, io: Io, repo_path: []const u8) ![]const u8 {
    const raw = try runGit(gpa, io, repo_path, &.{ "git", "rev-parse", "--show-toplevel" });
    return std.mem.trimEnd(u8, raw, "\n");
}

pub fn parseFileList(alloc: Allocator, raw: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        try out.append(alloc, line);
    }
    return out.toOwnedSlice(alloc);
}

fn runGit(gpa: Allocator, io: Io, repo_path: []const u8, argv: []const []const u8) ![]u8 {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = .{ .path = repo_path },
    });
    defer gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);
    if (res.term != .exited or res.term.exited != 0) {
        std.log.err("git failed in {s}: {s}", .{ repo_path, res.stderr });
        return error.GitFailed;
    }
    return res.stdout;
}

// ---- tests ----

test "parseFileList splits lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const paths = try parseFileList(a, "src/main.zig\nREADME.md\n");
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("README.md", paths[1]);
}

test "readLog + parseLog against a real temp repo" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp = ".zig-cache/tmp-git-test-repo";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, tmp) catch {};
    try cwd.createDirPath(io, tmp);
    defer cwd.deleteTree(io, tmp) catch {};

    const sh = struct {
        fn run(gpa_: Allocator, io_: Io, dir: []const u8, argv: []const []const u8) !void {
            const res = try std.process.run(gpa_, io_, .{
                .argv = argv,
                .cwd = .{ .path = dir },
            });
            defer gpa_.free(res.stdout);
            defer gpa_.free(res.stderr);
            try std.testing.expect(res.term == .exited and res.term.exited == 0);
        }
    };

    try sh.run(gpa, io, tmp, &.{ "git", "init", "-q" });
    try sh.run(gpa, io, tmp, &.{ "git", "config", "user.email", "t@example.com" });
    try sh.run(gpa, io, tmp, &.{ "git", "config", "user.name", "Tester" });
    try cwd.writeFile(io, .{
        .sub_path = ".zig-cache/tmp-git-test-repo/a.txt",
        .data = "one\ntwo\n",
    });
    try sh.run(gpa, io, tmp, &.{ "git", "add", "." });
    try sh.run(gpa, io, tmp, &.{ "git", "commit", "-q", "-m", "first" });

    const raw = try readLog(arena, io, tmp, null, .lines);
    const commits = try parse.parseLog(arena, raw, .lines);
    try std.testing.expectEqual(@as(usize, 1), commits.len);
    try std.testing.expectEqualStrings("t@example.com", commits[0].author_email);
    try std.testing.expectEqual(@as(usize, 1), commits[0].changes.len);
    try std.testing.expectEqualStrings("a.txt", commits[0].changes[0].path);
    try std.testing.expectEqual(@as(u32, 2), commits[0].changes[0].added);

    const raw_files = try listFiles(arena, io, tmp);
    const paths = try parseFileList(arena, raw_files);
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    try std.testing.expectEqualStrings("a.txt", paths[0]);

    try cwd.createDirPath(io, tmp ++ "/sub");
    try cwd.writeFile(io, .{
        .sub_path = tmp ++ "/sub/b.txt",
        .data = "x\n",
    });
    try sh.run(gpa, io, tmp, &.{ "git", "add", "." });
    try sh.run(gpa, io, tmp, &.{ "git", "commit", "-q", "-m", "second" });

    const top = try toplevel(arena, io, tmp ++ "/sub");
    try std.testing.expect(std.mem.endsWith(u8, top, "tmp-git-test-repo"));

    // Do not let the user's core.quotePath setting leak quoted pseudo-directory
    // names such as `"nested` into reports.
    try sh.run(gpa, io, tmp, &.{ "git", "config", "core.quotePath", "true" });
    try cwd.createDirPath(io, tmp ++ "/nested");
    try cwd.writeFile(io, .{
        .sub_path = tmp ++ "/nested/日本語.md",
        .data = "hello\n",
    });
    try sh.run(gpa, io, tmp, &.{ "git", "add", "." });
    try sh.run(gpa, io, tmp, &.{ "git", "commit", "-q", "-m", "non-ascii path" });

    const unicode_raw = try readLog(arena, io, tmp, null, .lines);
    const unicode_commits = try parse.parseLog(arena, unicode_raw, .lines);
    try std.testing.expectEqualStrings("nested/日本語.md", unicode_commits[0].changes[0].path);

    const unicode_files_raw = try listFiles(arena, io, tmp);
    const unicode_paths = try parseFileList(arena, unicode_files_raw);
    var found_unicode_path = false;
    for (unicode_paths) |path| {
        if (std.mem.eql(u8, path, "nested/日本語.md")) found_unicode_path = true;
    }
    try std.testing.expect(found_unicode_path);

    const changes_raw = try readLog(arena, io, tmp, null, .changes);
    const changes_commits = try parse.parseLog(arena, changes_raw, .changes);
    try std.testing.expectEqualStrings("nested/日本語.md", changes_commits[0].changes[0].path);
    try std.testing.expectEqual(@as(u32, 0), changes_commits[0].changes[0].added);

    try sh.run(gpa, io, tmp, &.{ "git", "mv", "nested/日本語.md", "nested/renamed.md" });
    try sh.run(gpa, io, tmp, &.{ "git", "commit", "-q", "-m", "rename path" });
    inline for (.{ model.OwnershipWeight.lines, model.OwnershipWeight.changes }) |weight| {
        const rename_raw = try readLog(arena, io, tmp, null, weight);
        const rename_commits = try parse.parseLog(arena, rename_raw, weight);
        try std.testing.expectEqual(@as(usize, 1), rename_commits[0].changes.len);
        try std.testing.expectEqualStrings("nested/renamed.md", rename_commits[0].changes[0].path);
    }
}
