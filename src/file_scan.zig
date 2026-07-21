const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const max_file_bytes: u64 = 4 * 1024 * 1024;
const binary_probe_bytes: usize = 1024;
const scan_buffer_bytes: usize = 64 * 1024;
pub const default_workers: usize = 2;
pub const max_workers: usize = 8;

pub const FileInfo = struct {
    path: []const u8,
    lines: u32,
};

pub const Options = struct {
    /// Clamped to the supported range.
    workers: usize = default_workers,
};

pub const Stats = struct {
    bytes_read: u64 = 0,
    binary_files: usize = 0,
    oversized_files: usize = 0,
    non_regular_files: usize = 0,
    unreadable_files: usize = 0,
    /// Workers actually started by the I/O implementation.
    workers_used: usize = 0,
};

pub const Result = struct {
    files: []FileInfo,
    stats: Stats,
};

const Outcome = union(enum) {
    text: struct { info: FileInfo, bytes_read: u64 },
    binary: u64,
    oversized: u64,
    non_regular,
    unreadable: u64,
};

const Context = struct {
    io: std.Io,
    dir: std.Io.Dir,
    paths: []const []const u8,
    outcomes: []?Outcome,
    next_index: std.atomic.Value(usize) = .init(0),
};

fn readChunk(reader: *std.Io.File.Reader, buffer: []u8) std.Io.Cancelable!?usize {
    return reader.interface.readSliceShort(buffer) catch {
        const read_err = reader.err.?;
        return switch (read_err) {
            error.Canceled => error.Canceled,
            else => null,
        };
    };
}

fn scanFile(io: std.Io, dir: std.Io.Dir, path: []const u8) std.Io.Cancelable!Outcome {
    var file = dir.openFile(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .{ .unreadable = 0 },
    };
    defer file.close(io);

    const stat = file.stat(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .{ .unreadable = 0 },
    };
    // The 4 MiB limit is exclusive.
    if (stat.kind != .file) return .non_regular;
    if (stat.size >= max_file_bytes) return .{ .oversized = 0 };

    var reader = file.reader(io, &.{});
    var probe: [binary_probe_bytes]u8 = undefined;
    var buffer: [scan_buffer_bytes]u8 = undefined;
    var total_bytes: u64 = 0;
    var lines: u32 = 0;
    var last_byte: u8 = 0;

    const probe_len = (try readChunk(&reader, &probe)) orelse return .{ .unreadable = 0 };
    if (probe_len > 0) {
        total_bytes = probe_len;
        if (std.mem.indexOfScalar(u8, probe[0..probe_len], 0) != null) return .{ .binary = total_bytes };
        for (probe[0..probe_len]) |byte| {
            if (byte == '\n') lines += 1;
        }
        last_byte = probe[probe_len - 1];
    }

    while (true) {
        const n = (try readChunk(&reader, &buffer)) orelse return .{ .unreadable = total_bytes };
        if (n == 0) break;
        total_bytes += n;
        // The file may grow after stat.
        if (total_bytes >= max_file_bytes) return .{ .oversized = total_bytes };
        for (buffer[0..n]) |byte| {
            if (byte == '\n') lines += 1;
        }
        last_byte = buffer[n - 1];
    }
    if (total_bytes > 0 and last_byte != '\n') lines += 1;
    return .{ .text = .{ .info = .{ .path = path, .lines = lines }, .bytes_read = total_bytes } };
}

fn worker(context: *Context) std.Io.Cancelable!void {
    while (true) {
        const index = context.next_index.fetchAdd(1, .monotonic);
        if (index >= context.paths.len) return;
        context.outcomes[index] = try scanFile(context.io, context.dir, context.paths[index]);
    }
}

/// Scans paths concurrently while preserving input order.
pub fn scan(
    result_alloc: Allocator,
    temp_alloc: Allocator,
    io: std.Io,
    repo_path: []const u8,
    paths: []const []const u8,
    options: Options,
) !Result {
    var dir = try std.Io.Dir.cwd().openDir(io, repo_path, .{});
    defer dir.close(io);

    if (paths.len == 0) return .{ .files = try result_alloc.alloc(FileInfo, 0), .stats = .{} };

    const outcomes = try temp_alloc.alloc(?Outcome, paths.len);
    defer temp_alloc.free(outcomes);
    @memset(outcomes, null);

    var context: Context = .{ .io = io, .dir = dir, .paths = paths, .outcomes = outcomes };
    const worker_count = @min(paths.len, @min(max_workers, @max(1, options.workers)));
    var group: std.Io.Group = .init;
    var spawned: usize = 0;
    while (spawned < worker_count) : (spawned += 1) {
        group.concurrent(io, worker, .{&context}) catch break;
    }
    if (spawned == 0) {
        try worker(&context);
    } else {
        try group.await(io);
    }

    var files: std.ArrayList(FileInfo) = .empty;
    var stats: Stats = .{ .workers_used = @max(1, spawned) };
    for (outcomes) |maybe_outcome| {
        switch (maybe_outcome.?) {
            .text => |text| {
                try files.append(result_alloc, text.info);
                stats.bytes_read += text.bytes_read;
            },
            .binary => |bytes_read| {
                stats.bytes_read += bytes_read;
                stats.binary_files += 1;
            },
            .oversized => |bytes_read| {
                stats.bytes_read += bytes_read;
                stats.oversized_files += 1;
            },
            .non_regular => stats.non_regular_files += 1,
            .unreadable => |bytes_read| {
                stats.bytes_read += bytes_read;
                stats.unreadable_files += 1;
            },
        }
    }
    return .{ .files = try files.toOwnedSlice(result_alloc), .stats = stats };
}

test "scan counts lines and classifies skipped files" {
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

    try cwd.writeFile(io, .{ .sub_path = tmp ++ "/text.txt", .data = "a\nb\nc\n" });
    try cwd.writeFile(io, .{ .sub_path = tmp ++ "/noeol.txt", .data = "a\nb" });
    try cwd.writeFile(io, .{ .sub_path = tmp ++ "/bin.dat", .data = "\x00\x01\x02" });
    try cwd.writeFile(io, .{ .sub_path = tmp ++ "/empty.txt", .data = "" });

    const chunked = try gpa.alloc(u8, scan_buffer_bytes + 3);
    defer gpa.free(chunked);
    @memset(chunked, 'x');
    chunked[scan_buffer_bytes - 1] = '\n';
    chunked[scan_buffer_bytes + 1] = '\n';
    try cwd.writeFile(io, .{ .sub_path = tmp ++ "/chunked.txt", .data = chunked });

    var late_nul: [1025]u8 = @splat('x');
    late_nul[1024] = 0;
    try cwd.writeFile(io, .{ .sub_path = tmp ++ "/late-nul.txt", .data = &late_nul });

    const result = try scan(arena, gpa, io, tmp, &.{
        "text.txt", "noeol.txt", "bin.dat", "chunked.txt", "late-nul.txt", "empty.txt", "missing.txt",
    }, .{ .workers = 2 });
    try std.testing.expectEqual(@as(usize, 5), result.files.len);
    try std.testing.expectEqual(@as(u32, 3), result.files[0].lines);
    try std.testing.expectEqual(@as(u32, 2), result.files[1].lines);
    try std.testing.expectEqualStrings("chunked.txt", result.files[2].path);
    try std.testing.expectEqual(@as(u32, 3), result.files[2].lines);
    try std.testing.expectEqualStrings("late-nul.txt", result.files[3].path);
    try std.testing.expectEqual(@as(u32, 1), result.files[3].lines);
    try std.testing.expectEqualStrings("empty.txt", result.files[4].path);
    try std.testing.expectEqual(@as(u32, 0), result.files[4].lines);
    try std.testing.expectEqual(@as(u64, 66_576), result.stats.bytes_read);
    try std.testing.expectEqual(@as(usize, 1), result.stats.binary_files);
    try std.testing.expectEqual(@as(usize, 1), result.stats.unreadable_files);
    try std.testing.expectEqual(@as(usize, 2), result.stats.workers_used);
}

test "scan skips a file at the size limit" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp = ".zig-cache/tmp-scan-limit-test";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, tmp) catch {};
    try cwd.createDirPath(io, tmp);
    defer cwd.deleteTree(io, tmp) catch {};
    const bytes = try gpa.alloc(u8, max_file_bytes);
    defer gpa.free(bytes);
    @memset(bytes, 'x');
    try cwd.writeFile(io, .{ .sub_path = tmp ++ "/limit.txt", .data = bytes });

    const result = try scan(arena, gpa, io, tmp, &.{"limit.txt"}, .{});
    try std.testing.expectEqual(@as(usize, 0), result.files.len);
    try std.testing.expectEqual(@as(usize, 1), result.stats.oversized_files);
    try std.testing.expectEqual(@as(u64, 0), result.stats.bytes_read);
}

test "scan preserves input order across workers" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp = ".zig-cache/tmp-scan-parallel-test";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, tmp) catch {};
    try cwd.createDirPath(io, tmp);
    defer cwd.deleteTree(io, tmp) catch {};

    var paths: std.ArrayList([]const u8) = .empty;
    for (0..9) |index| {
        const path = try std.fmt.allocPrint(arena, "file-{d}.txt", .{index});
        const full_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ tmp, path });
        try cwd.writeFile(io, .{ .sub_path = full_path, .data = "line\n" });
        try paths.append(arena, path);
    }

    const result = try scan(arena, gpa, io, tmp, paths.items, .{ .workers = 2 });
    try std.testing.expectEqual(paths.items.len, result.files.len);
    try std.testing.expectEqual(@as(usize, 2), result.stats.workers_used);
    for (result.files, paths.items) |info, path| {
        try std.testing.expectEqualStrings(path, info.path);
        try std.testing.expectEqual(@as(u32, 1), info.lines);
    }
}

test "scan follows regular links and skips non-regular targets" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp = ".zig-cache/tmp-scan-special-test";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, tmp) catch {};
    try cwd.createDirPath(io, tmp);
    defer cwd.deleteTree(io, tmp) catch {};
    try cwd.writeFile(io, .{ .sub_path = tmp ++ "/target.txt", .data = "line\n" });
    try cwd.symLink(io, "target.txt", tmp ++ "/link", .{});
    try cwd.symLink(io, "/dev/null", tmp ++ "/device", .{});

    const result = try scan(arena, gpa, io, tmp, &.{ "link", "device" }, .{});
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqualStrings("link", result.files[0].path);
    try std.testing.expectEqual(@as(u32, 1), result.files[0].lines);
    try std.testing.expectEqual(@as(usize, 1), result.stats.non_regular_files);
    try std.testing.expectEqual(@as(u64, 5), result.stats.bytes_read);
}
