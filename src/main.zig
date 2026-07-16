const std = @import("std");
const git = @import("git.zig");
const parse = @import("parse.zig");
const hotspot = @import("hotspot.zig");
const ownership = @import("ownership.zig");
const coupling = @import("coupling.zig");
const structure = @import("structure.zig");
const team = @import("team.zig");
const risk = @import("risk.zig");
const report = @import("report.zig");
const filter = @import("filter.zig");

const version = "0.1.0";

const usage =
    \\usage: fysis [repo_path] [options]
    \\
    \\Extracts decision-grade insight from a git repository:
    \\risk ranking, hotspots, knowledge silos / bus factor,
    \\change coupling, repository structure, team structure.
    \\
    \\options:
    \\  --since <date>          limit history, e.g. 2025-01-01
    \\  --top <n>               rows per text section (default 10)
    \\  --json                  machine-readable output
    \\  --exclude <glob>        exclude paths (repeatable; '*' wildcard,
    \\                          no '/' in pattern = match file name only)
    \\  --no-default-excludes   include lockfiles (Cargo.lock, yarn.lock, ...)
    \\  --version               show version
    \\  -h, --help              show this help
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo_path: []const u8 = ".";
    var since: ?[]const u8 = null;
    var top: usize = 10;
    var json_out = false;
    var use_default_excludes = true;
    var excludes: std.ArrayList([]const u8) = .empty;

    var it = try init.minimal.args.iterateAllocator(arena);
    defer it.deinit();
    _ = it.next(); // argv0
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, arg, "--since")) {
            const v = it.next() orelse std.process.fatal("--since requires a value", .{});
            since = try arena.dupe(u8, v);
        } else if (std.mem.eql(u8, arg, "--exclude")) {
            const v = it.next() orelse std.process.fatal("--exclude requires a value", .{});
            try excludes.append(arena, try arena.dupe(u8, v));
        } else if (std.mem.eql(u8, arg, "--no-default-excludes")) {
            use_default_excludes = false;
        } else if (std.mem.eql(u8, arg, "--top")) {
            const v = it.next() orelse std.process.fatal("--top requires a value", .{});
            top = std.fmt.parseInt(usize, v, 10) catch
                std.process.fatal("--top expects a number, got '{s}'", .{v});
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            var buf: [1024]u8 = undefined;
            var w = std.Io.File.stdout().writer(io, &buf);
            try w.interface.print("{s}", .{usage});
            try w.interface.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--version")) {
            var buf: [64]u8 = undefined;
            var w = std.Io.File.stdout().writer(io, &buf);
            try w.interface.print("fysis {s}\n", .{version});
            try w.interface.flush();
            return;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            std.process.fatal("unknown option '{s}'\n{s}", .{ arg, usage });
        } else {
            repo_path = try arena.dupe(u8, arg);
        }
    }

    repo_path = git.toplevel(arena, io, repo_path) catch |err| switch (err) {
        error.GitFailed => std.process.fatal("'{s}' is not inside a git repository", .{repo_path}),
        else => |e| return e,
    };

    const raw_log = git.readLog(arena, io, repo_path, since) catch |err| switch (err) {
        error.GitFailed => std.process.fatal("git log failed in '{s}' (empty repository?)", .{repo_path}),
        else => |e| return e,
    };
    if (use_default_excludes) try excludes.appendSlice(arena, &filter.default_excludes);

    const commits = try filter.filterCommits(arena, try parse.parseLog(arena, raw_log), excludes.items);
    const raw_files = try git.listFiles(arena, io, repo_path);
    const paths = try filter.filterPaths(arena, try git.parseFileList(arena, raw_files), excludes.items);
    const infos = try structure.scanFiles(arena, io, repo_path, paths);
    const now = std.Io.Timestamp.now(io, .real).toSeconds();

    const hotspots = try hotspot.compute(arena, commits, now);
    const own = try ownership.compute(arena, commits);
    const insight: report.Insight = .{
        .repo = repo_path,
        .hotspots = hotspots,
        .ownership = own,
        .coupling = try coupling.compute(arena, commits),
        .structure = try structure.assess(arena, infos),
        .team = try team.compute(arena, commits, now),
        .risks = try risk.compute(arena, hotspots, own.files, infos),
    };

    var buf: [8192]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    if (json_out) {
        try report.renderJson(&w.interface, insight);
    } else {
        try report.renderText(&w.interface, insight, top);
    }
    try w.interface.flush();
}

test {
    _ = @import("parse.zig");
    _ = @import("git.zig");
    _ = @import("hotspot.zig");
    _ = @import("ownership.zig");
    _ = @import("coupling.zig");
    _ = @import("structure.zig");
    _ = @import("team.zig");
    _ = @import("risk.zig");
    _ = @import("report.zig");
    _ = @import("pairkey.zig");
    _ = @import("filter.zig");
    _ = @import("identity.zig");
}
