const std = @import("std");
const Io = std.Io;

pub const AnalysisProgress = struct {
    io: Io,
    worker: ?Io.Future(void) = null,
    visible: bool = false,

    pub fn start(io: Io, enabled: bool) AnalysisProgress {
        var progress: AnalysisProgress = .{ .io = io };
        if (!enabled or !(Io.File.stderr().isTty(io) catch false)) return progress;
        if (!writeStatus(io, 0)) return progress;

        progress.worker = io.concurrent(update, .{io}) catch {
            clearStatus(io);
            return progress;
        };
        progress.visible = true;
        return progress;
    }

    pub fn stop(progress: *AnalysisProgress) void {
        if (progress.worker) |*worker| worker.cancel(progress.io);
        progress.worker = null;
        if (progress.visible) clearStatus(progress.io);
        progress.visible = false;
    }

    fn update(io: Io) void {
        var elapsed: u64 = 1;
        while (true) : (elapsed += 1) {
            io.sleep(.fromSeconds(1), .awake) catch return;
            if (!writeStatus(io, elapsed)) return;
        }
    }
};

fn writeStatus(io: Io, elapsed: u64) bool {
    var buffer: [128]u8 = undefined;
    const stderr = io.lockStderr(&buffer, .no_color) catch return false;
    defer io.unlockStderr();
    renderStatus(&stderr.file_writer.interface, elapsed) catch return false;
    stderr.file_writer.interface.flush() catch return false;
    return true;
}

fn clearStatus(io: Io) void {
    var buffer: [128]u8 = undefined;
    const stderr = io.lockStderr(&buffer, .no_color) catch return;
    defer io.unlockStderr();
    stderr.file_writer.interface.writeAll("\r                                                \r") catch return;
    stderr.file_writer.interface.flush() catch return;
}

fn renderStatus(w: *Io.Writer, elapsed: u64) !void {
    try w.print("\rAnalyzing repository... {d}s", .{elapsed});
}

test "progress status includes elapsed seconds" {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try renderStatus(&aw.writer, 12);
    try std.testing.expectEqualStrings("\rAnalyzing repository... 12s", aw.written());
}
