const std = @import("std");

fn endsWithIgnoreCase(value: []const u8, suffix: []const u8) bool {
    if (value.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(value[value.len - suffix.len ..], suffix);
}

pub fn isBot(name: []const u8, email: []const u8) bool {
    if (endsWithIgnoreCase(name, "[bot]")) return true;
    const local = if (std.mem.indexOfScalar(u8, email, '@')) |i| email[0..i] else email;
    return endsWithIgnoreCase(local, "[bot]");
}

test "isBot recognizes GitHub bot suffixes without broad name matching" {
    try std.testing.expect(isBot("dependabot[bot]", "bot@example.com"));
    try std.testing.expect(isBot("Dependabot", "123+dependabot[bot]@users.noreply.github.com"));
    try std.testing.expect(!isBot("Robot Smith", "robot@example.com"));
    try std.testing.expect(!isBot("botanist", "botanist@example.com"));
}
