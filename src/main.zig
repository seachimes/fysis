const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stdout().writer(init.io, &buf);
    try w.interface.print("repo-insight 0.1.0\n", .{});
    try w.interface.flush();
}

test "sanity" {
    try std.testing.expect(true);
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
}
