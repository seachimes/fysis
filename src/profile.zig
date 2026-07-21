const std = @import("std");
const file_scan = @import("file_scan.zig");
const model = @import("model.zig");

const max_phases = 16;

const Entry = struct {
    name: []const u8,
    nanoseconds: i96,
};

pub const Counts = struct {
    commits: usize,
    changes: usize,
    tracked_files: usize,
    text_files: usize,
    ownership_weight: model.OwnershipWeight,
    scan: file_scan.Stats,
};

pub const Profile = struct {
    io: std.Io,
    enabled: bool,
    started: std.Io.Timestamp,
    last: std.Io.Timestamp,
    entries: [max_phases]Entry = undefined,
    entries_len: usize = 0,

    pub fn start(io: std.Io, enabled: bool) Profile {
        const now = std.Io.Timestamp.now(io, .awake);
        return .{ .io = io, .enabled = enabled, .started = now, .last = now };
    }

    pub fn mark(profile: *Profile, name: []const u8) void {
        if (!profile.enabled) return;
        const now = std.Io.Timestamp.now(profile.io, .awake);
        std.debug.assert(profile.entries_len < profile.entries.len);
        profile.entries[profile.entries_len] = .{
            .name = name,
            .nanoseconds = profile.last.durationTo(now).toNanoseconds(),
        };
        profile.entries_len += 1;
        profile.last = now;
    }

    pub fn write(profile: *const Profile, writer: *std.Io.Writer, counts: Counts) !void {
        if (!profile.enabled) return;
        try writer.print(
            "\nProfile: {d} commits, {d} file changes, {d} tracked files, {d} text files\n",
            .{ counts.commits, counts.changes, counts.tracked_files, counts.text_files },
        );
        try writer.print("Ownership weighting: {s}\n", .{counts.ownership_weight.description()});
        try writer.print(
            "Scan: {d} bytes read, {d} workers, {d} binary, {d} oversized, {d} non-regular, {d} unreadable\n",
            .{
                counts.scan.bytes_read,
                counts.scan.workers_used,
                counts.scan.binary_files,
                counts.scan.oversized_files,
                counts.scan.non_regular_files,
                counts.scan.unreadable_files,
            },
        );
        for (profile.entries[0..profile.entries_len]) |entry| {
            const milliseconds = @as(f64, @floatFromInt(entry.nanoseconds)) / std.time.ns_per_ms;
            try writer.print("  {s}: {d:.2} ms\n", .{ entry.name, milliseconds });
        }
        const total_ms = @as(f64, @floatFromInt(profile.started.durationTo(profile.last).toNanoseconds())) / std.time.ns_per_ms;
        try writer.print("  total analysis: {d:.2} ms\n", .{total_ms});
    }
};

test "profile writes phase timings and input counts" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var profile = Profile.start(io, true);
    profile.mark("scan files");
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try profile.write(&output.writer, .{
        .commits = 2,
        .changes = 3,
        .tracked_files = 4,
        .text_files = 4,
        .ownership_weight = .changes,
        .scan = .{
            .bytes_read = 1024,
            .binary_files = 1,
            .oversized_files = 2,
            .non_regular_files = 3,
            .unreadable_files = 4,
            .workers_used = 2,
        },
    });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "2 commits, 3 file changes") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "change events (one per commit)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "scan files:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "1024 bytes read, 2 workers") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "total analysis:") != null);
}
