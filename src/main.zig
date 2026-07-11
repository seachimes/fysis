const std = @import("std");

pub fn main() void {
    std.debug.print("repo-insight v0.1.0\n", .{});
}

test "basic_import" {
    _ = @import("std");
}
