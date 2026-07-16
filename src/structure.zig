const std = @import("std");
const Allocator = std.mem.Allocator;

pub const long_file_threshold: u32 = 400;

pub const FileInfo = struct {
    path: []const u8,
    lines: u32,
};

pub const StructureReport = struct {
    /// Files remaining after path exclusions, including binary and oversized files.
    included_tracked_files: u32,
    /// Text files successfully scanned for line-based metrics.
    total_files: u32,
    total_lines: u64,
    avg_file_lines: f64,
    long_files: []FileInfo,
    long_file_ratio: f64,
    max_depth: u32,
    has_readme: bool,
    has_agent_docs: bool,
};

pub fn scanFiles(
    result_alloc: Allocator,
    temp_alloc: Allocator,
    io: std.Io,
    repo_path: []const u8,
    paths: []const []const u8,
) ![]FileInfo {
    var dir = try std.Io.Dir.cwd().openDir(io, repo_path, .{});
    defer dir.close(io);

    var out: std.ArrayList(FileInfo) = .empty;
    for (paths) |p| {
        const bytes = dir.readFileAlloc(io, p, temp_alloc, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer temp_alloc.free(bytes);
        const probe_len = @min(bytes.len, 1024);
        if (std.mem.indexOfScalar(u8, bytes[0..probe_len], 0) != null) continue; // binary
        var lines: u32 = 0;
        for (bytes) |b| {
            if (b == '\n') lines += 1;
        }
        if (bytes.len > 0 and bytes[bytes.len - 1] != '\n') lines += 1;
        try out.append(result_alloc, .{ .path = p, .lines = lines });
    }
    return out.toOwnedSlice(result_alloc);
}

pub fn assess(alloc: Allocator, files: []const FileInfo, tracked_files: usize) !StructureReport {
    var total_lines: u64 = 0;
    var long: std.ArrayList(FileInfo) = .empty;
    var max_depth: u32 = 0;
    var has_readme = false;
    var has_agent_docs = false;

    for (files) |f| {
        total_lines += f.lines;
        if (f.lines > long_file_threshold) try long.append(alloc, f);
        var depth: u32 = 1;
        for (f.path) |ch| {
            if (ch == '/') depth += 1;
        }
        if (depth > max_depth) max_depth = depth;
        const base = if (std.mem.lastIndexOfScalar(u8, f.path, '/')) |i| f.path[i + 1 ..] else f.path;
        if (std.ascii.eqlIgnoreCase(base, "readme.md")) has_readme = true;
        if (std.mem.eql(u8, base, "CLAUDE.md") or std.mem.eql(u8, base, "AGENTS.md")) has_agent_docs = true;
    }

    std.mem.sort(FileInfo, long.items, {}, struct {
        fn desc(_: void, x: FileInfo, y: FileInfo) bool {
            if (x.lines != y.lines) return x.lines > y.lines;
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.desc);

    const n: f64 = @floatFromInt(files.len);
    const long_ratio: f64 = if (files.len == 0) 0 else @as(f64, @floatFromInt(long.items.len)) / n;
    const avg: f64 = if (files.len == 0) 0 else @as(f64, @floatFromInt(total_lines)) / n;

    return .{
        .included_tracked_files = @intCast(tracked_files),
        .total_files = @intCast(files.len),
        .total_lines = total_lines,
        .avg_file_lines = avg,
        .long_files = try long.toOwnedSlice(alloc),
        .long_file_ratio = long_ratio,
        .max_depth = max_depth,
        .has_readme = has_readme,
        .has_agent_docs = has_agent_docs,
    };
}

// ---- tests ----

test "assess: reports a clean small repository" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const files = [_]FileInfo{
        .{ .path = "README.md", .lines = 50 },
        .{ .path = "CLAUDE.md", .lines = 20 },
        .{ .path = "src/main.zig", .lines = 100 },
        .{ .path = "src/util.zig", .lines = 120 },
    };
    const rep = try assess(a, &files, files.len);
    try std.testing.expectEqual(@as(u32, 4), rep.included_tracked_files);
    try std.testing.expectEqual(@as(u32, 4), rep.total_files);
    try std.testing.expectEqual(@as(u32, 2), rep.max_depth);
    try std.testing.expect(rep.has_readme);
    try std.testing.expect(rep.has_agent_docs);
    try std.testing.expectEqual(@as(usize, 0), rep.long_files.len);
}

test "assess: reports large-file ratio and average deterministically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const files = [_]FileInfo{
        .{ .path = "src/god.zig", .lines = 500 },
        .{ .path = "src/a.zig", .lines = 100 },
        .{ .path = "src/b.zig", .lines = 100 },
        .{ .path = "src/c.zig", .lines = 100 },
    };
    const rep = try assess(a, &files, files.len);
    try std.testing.expectEqual(@as(usize, 1), rep.long_files.len);
    try std.testing.expectEqualStrings("src/god.zig", rep.long_files[0].path);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), rep.long_file_ratio, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 200), rep.avg_file_lines, 0.0001);
}

test "scanFiles: counts lines and skips binary" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp = ".zig-cache/tmp-scan-test";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, tmp) catch {};
    try cwd.createDirPath(io, tmp);
    defer cwd.deleteTree(io, tmp) catch {};

    try cwd.writeFile(io, .{ .sub_path = ".zig-cache/tmp-scan-test/text.txt", .data = "a\nb\nc\n" });
    try cwd.writeFile(io, .{ .sub_path = ".zig-cache/tmp-scan-test/noeol.txt", .data = "a\nb" });
    try cwd.writeFile(io, .{ .sub_path = ".zig-cache/tmp-scan-test/bin.dat", .data = "\x00\x01\x02" });

    const paths = [_][]const u8{ "text.txt", "noeol.txt", "bin.dat", "missing.txt" };
    const infos = try scanFiles(arena, gpa, io, tmp, &paths);
    try std.testing.expectEqual(@as(usize, 2), infos.len);
    try std.testing.expectEqual(@as(u32, 3), infos[0].lines);
    try std.testing.expectEqual(@as(u32, 2), infos[1].lines);
}

test "assess: empty file list does not divide by zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rep = try assess(a, &.{}, 0);
    try std.testing.expectEqual(@as(u32, 0), rep.total_files);
    try std.testing.expectEqual(@as(f64, 0), rep.avg_file_lines);
}

test "assess: distinguishes tracked files from analyzed text files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const files = [_]FileInfo{.{ .path = "src/main.zig", .lines = 10 }};
    const rep = try assess(arena.allocator(), &files, 3);
    try std.testing.expectEqual(@as(u32, 3), rep.included_tracked_files);
    try std.testing.expectEqual(@as(u32, 1), rep.total_files);
}
