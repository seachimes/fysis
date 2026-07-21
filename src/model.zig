pub const OwnershipWeight = enum {
    lines,
    changes,

    pub fn description(weight: OwnershipWeight) []const u8 {
        return switch (weight) {
            .lines => "changed lines (logarithmic)",
            .changes => "change events (one per commit)",
        };
    }
};

pub const FileChange = struct {
    path: []const u8,
    added: u32,
    deleted: u32 = 0,
};

pub const Commit = struct {
    hash: []const u8,
    author_name: []const u8,
    author_email: []const u8,
    /// unix seconds (author time)
    timestamp: i64,
    changes: []const FileChange,
    /// Number of paths before current-file and user exclusion filters.
    original_change_count: usize = 0,
};
