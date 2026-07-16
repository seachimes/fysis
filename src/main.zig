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
const progress = @import("progress.zig");

const version = "0.4.0";

const Format = enum {
    text,
    markdown,
    json,

    fn parse(value: []const u8) ?Format {
        if (std.mem.eql(u8, value, "text")) return .text;
        if (std.mem.eql(u8, value, "markdown") or std.mem.eql(u8, value, "md")) return .markdown;
        if (std.mem.eql(u8, value, "json")) return .json;
        return null;
    }

    fn extension(format: Format) []const u8 {
        return switch (format) {
            .text => "txt",
            .markdown => "md",
            .json => "json",
        };
    }
};

const usage =
    \\usage: fysis [repo_path] [options]
    \\
    \\Extracts decision-grade insight from a git repository:
    \\risk ranking, hotspots, knowledge silos / bus factor,
    \\change coupling, repository structure, team structure.
    \\Structure and Risk scan Git-tracked files only;
    \\untracked and ignored files are not included.
    \\
    \\options:
    \\  --since <date>          limit history, e.g. 2025-01-01
    \\  -f, --format <format>   text, markdown, or json (default text)
    \\  -o, --output <path>     write to a file; a directory uses a default name
    \\  --top <n>               rows per section (default 10)
    \\  -a, --all               include all rows
    \\  --json                  alias for --format json
    \\  -x, --exclude <glob>    exclude paths (repeatable; '*' wildcard,
    \\                          no '/' = match any path component)
    \\  --include-deleted       include deleted and renamed paths in history
    \\  --no-default-excludes   include lockfiles (Cargo.lock, yarn.lock, ...)
    \\  -q, --quiet             hide analysis progress
    \\  --version               show version
    \\  -h, --help              show this help
    \\
;

fn defaultOutputPath(alloc: std.mem.Allocator, directory: []const u8, repo_path: []const u8, format: Format) ![]const u8 {
    const filename = try std.fmt.allocPrint(alloc, "{s}-fysis-report.{s}", .{
        std.fs.path.basename(repo_path), format.extension(),
    });
    defer alloc.free(filename);
    return std.fs.path.join(alloc, &.{ directory, filename });
}

fn resolveOutputPath(
    alloc: std.mem.Allocator,
    io: std.Io,
    requested: []const u8,
    repo_path: []const u8,
    format: Format,
) ![]const u8 {
    const stat = std.Io.Dir.cwd().statFile(io, requested, .{}) catch |err| switch (err) {
        error.FileNotFound => return requested,
        else => return err,
    };
    if (stat.kind != .directory) return requested;
    return defaultOutputPath(alloc, requested, repo_path, format);
}

fn render(w: *std.Io.Writer, format: Format, insight: report.Insight, limit: ?usize) !void {
    switch (format) {
        .text => try report.renderText(w, insight, limit),
        .markdown => try report.renderMarkdown(w, insight, limit),
        .json => try report.renderJson(w, insight, limit),
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo_path: []const u8 = ".";
    var since: ?[]const u8 = null;
    var top: usize = 10;
    var top_set = false;
    var all = false;
    var format: Format = .text;
    var format_set = false;
    var output: ?[]const u8 = null;
    var use_default_excludes = true;
    var quiet = false;
    var current_only = false;
    var include_deleted = false;
    var excludes: std.ArrayList([]const u8) = .empty;
    var repo_path_set = false;

    var it = try init.minimal.args.iterateAllocator(arena);
    defer it.deinit();
    _ = it.next(); // argv0
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            if (format_set and format != .json) {
                std.process.fatal("--json conflicts with --format {s}", .{@tagName(format)});
            }
            format = .json;
            format_set = true;
        } else if (std.mem.eql(u8, arg, "--format") or std.mem.eql(u8, arg, "-f")) {
            const v = it.next() orelse std.process.fatal("{s} requires a value", .{arg});
            const parsed = Format.parse(v) orelse
                std.process.fatal("unsupported format '{s}' (expected text, markdown, or json)", .{v});
            if (format_set and format != parsed) {
                std.process.fatal("conflicting output formats: {s} and {s}", .{ @tagName(format), @tagName(parsed) });
            }
            format = parsed;
            format_set = true;
        } else if (std.mem.eql(u8, arg, "--output") or std.mem.eql(u8, arg, "-o")) {
            const v = it.next() orelse std.process.fatal("{s} requires a value", .{arg});
            output = try arena.dupe(u8, v);
        } else if (std.mem.eql(u8, arg, "--since")) {
            const v = it.next() orelse std.process.fatal("--since requires a value", .{});
            since = try arena.dupe(u8, v);
        } else if (std.mem.eql(u8, arg, "--exclude") or std.mem.eql(u8, arg, "-x")) {
            const v = it.next() orelse std.process.fatal("{s} requires a value", .{arg});
            try excludes.append(arena, try arena.dupe(u8, v));
        } else if (std.mem.eql(u8, arg, "--no-default-excludes")) {
            use_default_excludes = false;
        } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet = true;
        } else if (std.mem.eql(u8, arg, "--current-only")) {
            current_only = true;
        } else if (std.mem.eql(u8, arg, "--include-deleted")) {
            include_deleted = true;
        } else if (std.mem.eql(u8, arg, "--top")) {
            const v = it.next() orelse std.process.fatal("--top requires a value", .{});
            top = std.fmt.parseInt(usize, v, 10) catch
                std.process.fatal("--top expects a number, got '{s}'", .{v});
            if (top == 0) std.process.fatal("--top expects a positive number", .{});
            top_set = true;
        } else if (std.mem.eql(u8, arg, "--all") or std.mem.eql(u8, arg, "-a")) {
            all = true;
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
            if (repo_path_set) std.process.fatal("multiple repository paths provided", .{});
            repo_path = try arena.dupe(u8, arg);
            repo_path_set = true;
        }
    }

    if (all and top_set) std.process.fatal("--all cannot be combined with --top", .{});
    if (current_only and include_deleted) {
        std.process.fatal("--current-only cannot be combined with --include-deleted", .{});
    }

    repo_path = git.toplevel(arena, io, repo_path) catch |err| switch (err) {
        error.GitFailed => std.process.fatal("'{s}' is not inside a git repository", .{repo_path}),
        else => |e| return e,
    };

    var analysis_progress = progress.AnalysisProgress.start(io, !quiet);
    defer analysis_progress.stop();

    const raw_log = git.readLog(arena, io, repo_path, since) catch |err| switch (err) {
        error.GitFailed => std.process.fatal("git log failed in '{s}' (empty repository?)", .{repo_path}),
        else => |e| return e,
    };
    if (use_default_excludes) try excludes.appendSlice(arena, &filter.default_excludes);

    const raw_files = try git.listFiles(arena, io, repo_path);
    const paths = try filter.filterPaths(arena, try git.parseFileList(arena, raw_files), excludes.items);
    const commits = try filter.filterCommits(arena, init.gpa, try parse.parseLog(arena, raw_log), .{
        .excludes = excludes.items,
        .current_paths = if (include_deleted) null else paths,
    });
    const infos = try structure.scanFiles(arena, init.gpa, io, repo_path, paths);
    const now = std.Io.Timestamp.now(io, .real).toSeconds();

    const hotspots = try hotspot.compute(arena, init.gpa, commits, now);
    const own = try ownership.compute(arena, init.gpa, commits);
    const insight: report.Insight = .{
        .repo = repo_path,
        .history_scope = if (include_deleted) .all_committed_paths else .current_files,
        .hotspots = hotspots,
        .ownership = own,
        .coupling = try coupling.compute(arena, init.gpa, commits),
        .structure = try structure.assess(arena, infos, paths.len),
        .team = try team.compute(arena, init.gpa, commits, now),
        .risks = try risk.compute(arena, init.gpa, hotspots, own.files, infos),
    };
    analysis_progress.stop();

    const limit: ?usize = if (all) null else top;
    var buf: [8192]u8 = undefined;
    if (output == null or std.mem.eql(u8, output.?, "-")) {
        var w = std.Io.File.stdout().writer(io, &buf);
        try render(&w.interface, format, insight, limit);
        try w.interface.flush();
    } else {
        const output_path = try resolveOutputPath(arena, io, output.?, repo_path, format);
        var file = std.Io.Dir.cwd().createFile(io, output_path, .{}) catch |err|
            std.process.fatal("cannot write output '{s}': {s}", .{ output_path, @errorName(err) });
        defer file.close(io);
        var w = file.writer(io, &buf);
        try render(&w.interface, format, insight, limit);
        try w.interface.flush();
    }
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
    _ = @import("progress.zig");
}

test "Format.parse accepts documented formats and alias" {
    try std.testing.expectEqual(Format.text, Format.parse("text").?);
    try std.testing.expectEqual(Format.markdown, Format.parse("markdown").?);
    try std.testing.expectEqual(Format.markdown, Format.parse("md").?);
    try std.testing.expectEqual(Format.json, Format.parse("json").?);
    try std.testing.expectEqual(@as(?Format, null), Format.parse("yaml"));
}

test "defaultOutputPath uses repository name and format extension" {
    const path = try defaultOutputPath(std.testing.allocator, "/tmp", "/work/fysis", .markdown);
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/tmp/fysis-fysis-report.md", path);
}
