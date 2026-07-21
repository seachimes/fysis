const std = @import("std");
const file_scan = @import("file_scan.zig");
const Allocator = std.mem.Allocator;

pub const long_file_threshold: u32 = 400;
pub const FileInfo = file_scan.FileInfo;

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

pub fn assess(alloc: Allocator, files: []const FileInfo, tracked_files: usize) !StructureReport {
    var total_lines: u64 = 0;
    var long: std.ArrayList(FileInfo) = .empty;
    var max_depth: u32 = 0;
    var has_readme = false;
    var has_agent_docs = false;

    for (files) |file| {
        total_lines += file.lines;
        if (file.lines > long_file_threshold) try long.append(alloc, file);
        var depth: u32 = 1;
        for (file.path) |char| {
            if (char == '/') depth += 1;
        }
        max_depth = @max(max_depth, depth);
        const basename = if (std.mem.lastIndexOfScalar(u8, file.path, '/')) |index|
            file.path[index + 1 ..]
        else
            file.path;
        if (std.ascii.eqlIgnoreCase(basename, "readme.md")) has_readme = true;
        if (std.mem.eql(u8, basename, "CLAUDE.md") or std.mem.eql(u8, basename, "AGENTS.md")) has_agent_docs = true;
    }

    std.mem.sort(FileInfo, long.items, {}, struct {
        fn desc(_: void, x: FileInfo, y: FileInfo) bool {
            if (x.lines != y.lines) return x.lines > y.lines;
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.desc);

    const file_count: f64 = @floatFromInt(files.len);
    const long_file_ratio = if (files.len == 0) 0 else @as(f64, @floatFromInt(long.items.len)) / file_count;
    return .{
        .included_tracked_files = @intCast(tracked_files),
        .total_files = @intCast(files.len),
        .total_lines = total_lines,
        .avg_file_lines = if (files.len == 0) 0 else @as(f64, @floatFromInt(total_lines)) / file_count,
        .long_files = try long.toOwnedSlice(alloc),
        .long_file_ratio = long_file_ratio,
        .max_depth = max_depth,
        .has_readme = has_readme,
        .has_agent_docs = has_agent_docs,
    };
}

test "assess reports structure deterministically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const files = [_]FileInfo{
        .{ .path = "README.md", .lines = 50 },
        .{ .path = "CLAUDE.md", .lines = 20 },
        .{ .path = "src/god.zig", .lines = 500 },
        .{ .path = "src/util.zig", .lines = 120 },
    };

    const report = try assess(arena.allocator(), &files, files.len);
    try std.testing.expectEqual(@as(u32, 4), report.included_tracked_files);
    try std.testing.expectEqual(@as(u32, 4), report.total_files);
    try std.testing.expectEqual(@as(u64, 690), report.total_lines);
    try std.testing.expectApproxEqAbs(@as(f64, 172.5), report.avg_file_lines, 0.0001);
    try std.testing.expectEqual(@as(usize, 1), report.long_files.len);
    try std.testing.expectEqualStrings("src/god.zig", report.long_files[0].path);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), report.long_file_ratio, 0.0001);
    try std.testing.expectEqual(@as(u32, 2), report.max_depth);
    try std.testing.expect(report.has_readme);
    try std.testing.expect(report.has_agent_docs);
}

test "assess handles an empty file list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try assess(arena.allocator(), &.{}, 0);
    try std.testing.expectEqual(@as(u32, 0), report.total_files);
    try std.testing.expectEqual(@as(f64, 0), report.avg_file_lines);
    try std.testing.expectEqual(@as(f64, 0), report.long_file_ratio);
}

test "assess distinguishes tracked files from analyzed text files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const files = [_]FileInfo{.{ .path = "src/main.zig", .lines = 10 }};
    const report = try assess(arena.allocator(), &files, 3);
    try std.testing.expectEqual(@as(u32, 3), report.included_tracked_files);
    try std.testing.expectEqual(@as(u32, 1), report.total_files);
}
