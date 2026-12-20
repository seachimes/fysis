const std = @import("std");
const builtin = @import("builtin");

const api_url = "https://api.github.com/repos/seachimes/fysis/releases/latest";
const receipt_name = ".fysis-install-receipt";
const receipt_contents = "fysis-standalone-v1\n";
const max_metadata_size = 1024 * 1024;
const max_asset_size = 64 * 1024 * 1024;

const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    fn parse(text: []const u8) !Version {
        const value = if (std.mem.startsWith(u8, text, "v")) text[1..] else text;
        var parts = std.mem.splitScalar(u8, value, '.');
        const major = parts.next() orelse return error.InvalidVersion;
        const minor = parts.next() orelse return error.InvalidVersion;
        const patch = parts.next() orelse return error.InvalidVersion;
        if (parts.next() != null or major.len == 0 or minor.len == 0 or patch.len == 0) {
            return error.InvalidVersion;
        }
        return .{
            .major = std.fmt.parseInt(u32, major, 10) catch return error.InvalidVersion,
            .minor = std.fmt.parseInt(u32, minor, 10) catch return error.InvalidVersion,
            .patch = std.fmt.parseInt(u32, patch, 10) catch return error.InvalidVersion,
        };
    }

    fn order(a: Version, b: Version) std.math.Order {
        inline for (.{ "major", "minor", "patch" }) |field| {
            const result = std.math.order(@field(a, field), @field(b, field));
            if (result != .eq) return result;
        }
        return .eq;
    }
};

const ApiAsset = struct {
    name: []const u8,
    browser_download_url: []const u8,
    size: u64,
    digest: ?[]const u8 = null,
    state: []const u8,
};

const ApiRelease = struct {
    tag_name: []const u8,
    draft: bool,
    prerelease: bool,
    assets: []const ApiAsset,
};

const Release = struct {
    version: Version,
    tag: []const u8,
    url: []const u8,
    size: usize,
    digest: [32]u8,
};

fn platformAssetName(buffer: *[64]u8) error{UnsupportedPlatform}![]const u8 {
    const arch = switch (builtin.target.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => return error.UnsupportedPlatform,
    };
    const os = switch (builtin.target.os.tag) {
        .linux => "linux",
        .macos => "macos",
        else => return error.UnsupportedPlatform,
    };
    return std.mem.print(buffer, "fysis-{s}-{s}", .{ arch, os }) catch unreachable;
}

fn parseDigest(value: []const u8) ![32]u8 {
    const prefix = "sha256:";
    if (!std.mem.startsWith(u8, value, prefix) or value.len != prefix.len + 64) {
        return error.InvalidRelease;
    }
    var digest: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&digest, value[prefix.len..]) catch return error.InvalidRelease;
    return digest;
}

fn parseRelease(arena: std.mem.Allocator, json: []const u8, asset_name: []const u8) !Release {
    const release = std.json.parseFromSliceLeaky(ApiRelease, arena, json, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidRelease;
    if (release.draft or release.prerelease or !std.mem.startsWith(u8, release.tag_name, "v")) {
        return error.InvalidRelease;
    }
    const release_version = Version.parse(release.tag_name) catch return error.InvalidRelease;

    for (release.assets) |asset| {
        if (!std.mem.eql(u8, asset.name, asset_name)) continue;
        if (!std.mem.eql(u8, asset.state, "uploaded")) return error.InvalidRelease;
        if (!std.mem.startsWith(u8, asset.browser_download_url, "https://")) return error.InvalidRelease;
        if (asset.size == 0 or asset.size > max_asset_size) return error.InvalidRelease;
        const digest = asset.digest orelse return error.InvalidRelease;
        return .{
            .version = release_version,
            .tag = release.tag_name,
            .url = asset.browser_download_url,
            .size = @intCast(asset.size),
            .digest = try parseDigest(digest),
        };
    }
    return error.NoReleaseAsset;
}

fn fetch(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    limit: usize,
    extra_headers: []const std.http.Header,
) ![]u8 {
    const buffer = try allocator.alloc(u8, limit + 1);
    errdefer allocator.free(buffer);
    var writer = std.Io.Writer.fixed(buffer);
    const result = client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &writer,
        .headers = .{ .user_agent = .{ .override = "fysis-updater" } },
        .extra_headers = extra_headers,
    }) catch |err| switch (err) {
        error.WriteFailed => return error.ResponseTooLarge,
        else => |e| return e,
    };
    if (result.status != .ok) return error.HttpStatus;
    return allocator.realloc(buffer, writer.buffered().len);
}

fn verifyAsset(bytes: []const u8, release: Release) !void {
    if (bytes.len != release.size) return error.ChecksumMismatch;
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
    if (!std.crypto.timing_safe.eql([32]u8, actual, release.digest)) {
        return error.ChecksumMismatch;
    }
}

fn validateReceipt(io: std.Io, dir: std.Io.Dir) !std.Io.File {
    var file = dir.openFile(io, receipt_name, .{ .lock = .exclusive }) catch return error.UnmanagedInstall;
    errdefer file.close(io);
    var buffer: [receipt_contents.len + 1]u8 = undefined;
    const count = file.readPositionalAll(io, &buffer, 0) catch return error.UnmanagedInstall;
    if (!std.mem.eql(u8, buffer[0..count], receipt_contents)) return error.UnmanagedInstall;
    return file;
}

fn install(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    dir_path: []const u8,
    target_name: []const u8,
    bytes: []const u8,
    tag: []const u8,
) !void {
    var random: [8]u8 = undefined;
    try std.Io.randomSecure(io, &random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    var name_buffer: [64]u8 = undefined;
    const temp_name = try std.mem.print(&name_buffer, ".fysis-update-{s}", .{suffix});

    const private_permissions: std.Io.File.Permissions = if (builtin.target.os.tag == .windows)
        .default_file
    else
        .fromMode(0o600);
    const executable_permissions: std.Io.File.Permissions = if (builtin.target.os.tag == .windows)
        .executable_file
    else
        .fromMode(0o755);
    var staged = try dir.createFile(io, temp_name, .{
        .exclusive = true,
        .permissions = private_permissions,
    });
    var staged_open = true;
    defer if (staged_open) staged.close(io);
    defer dir.deleteFile(io, temp_name) catch {};
    try staged.writeStreamingAll(io, bytes);
    try staged.setPermissions(io, executable_permissions);
    try staged.sync(io);
    staged.close(io);
    staged_open = false;

    const staged_path = try std.Io.Dir.path.join(allocator, &.{ dir_path, temp_name });
    defer allocator.free(staged_path);
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ staged_path, "--version" },
        .stdout_limit = .limited(128),
        .stderr_limit = .limited(1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const expected = try allocator.print("fysis {s}", .{tag[1..]});
    defer allocator.free(expected);
    if (result.term != .exited or result.term.exited != 0 or
        !std.mem.eql(u8, std.mem.trim(u8, result.stdout, " \r\n\t"), expected))
    {
        return error.InvalidBinary;
    }
    try dir.rename(temp_name, dir, target_name, io);
}

pub fn run(init: std.process.Init, current: []const u8) !void {
    const io = init.io;
    const executable = try std.process.executablePathAlloc(io, init.gpa);
    defer init.gpa.free(executable);
    const dir_path = std.Io.Dir.path.dirname(executable) orelse return error.UnmanagedInstall;
    const target_name = std.Io.Dir.path.basename(executable);
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{});
    defer dir.close(io);
    var receipt = try validateReceipt(io, dir);
    defer receipt.close(io);

    var client: std.http.Client = .{ .allocator = init.gpa, .io = io };
    defer client.deinit();
    try client.initDefaultProxies(init.arena.allocator(), init.environ_map);

    var asset_buffer: [64]u8 = undefined;
    const asset_name = try platformAssetName(&asset_buffer);
    const metadata = try fetch(init.gpa, &client, api_url, max_metadata_size, &.{
        .{ .name = "accept", .value = "application/vnd.github+json" },
        .{ .name = "x-github-api-version", .value = "2022-11-28" },
    });
    defer init.gpa.free(metadata);
    const release = try parseRelease(init.arena.allocator(), metadata, asset_name);
    const installed = Version.parse(current) catch return error.InvalidRelease;

    var output_buffer: [256]u8 = undefined;
    var output = std.Io.File.stdout().writer(io, &output_buffer);
    if (release.version.order(installed) != .gt) {
        try output.interface.print("fysis {s} is already up to date\n", .{current});
        try output.interface.flush();
        return;
    }

    try output.interface.print("Updating fysis {s} -> {s} ...\n", .{ current, release.tag[1..] });
    try output.interface.flush();
    const asset = try fetch(init.gpa, &client, release.url, release.size, &.{});
    defer init.gpa.free(asset);
    try verifyAsset(asset, release);
    try install(init.gpa, io, dir, dir_path, target_name, asset, release.tag);
    try output.interface.print("Updated fysis to {s}\n", .{release.tag[1..]});
    try output.interface.flush();
}

test "Version parses stable semantic versions and orders them" {
    try std.testing.expectEqual(std.math.Order.lt, (try Version.parse("0.5.1")).order(try Version.parse("v0.6.0")));
    try std.testing.expectEqual(std.math.Order.eq, (try Version.parse("v2.3.4")).order(try Version.parse("2.3.4")));
    try std.testing.expectError(error.InvalidVersion, Version.parse("1.2.3-beta"));
    try std.testing.expectError(error.InvalidVersion, Version.parse("1.2"));
}

test "release parser selects a verified raw platform asset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"tag_name":"v1.2.3","draft":false,"prerelease":false,"assets":[
        \\{"name":"fysis-x86_64-linux","browser_download_url":"https://example.test/fysis","size":3,"digest":"sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","state":"uploaded"}]}
    ;
    const release = try parseRelease(arena.allocator(), json, "fysis-x86_64-linux");
    try std.testing.expectEqual(@as(usize, 3), release.size);
    try verifyAsset("abc", release);
    try std.testing.expectError(error.ChecksumMismatch, verifyAsset("abd", release));
}

test "release parser rejects assets without a digest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"tag_name":"v1.2.3","draft":false,"prerelease":false,"assets":[
        \\{"name":"fixture-x86_64-linux","browser_download_url":"https://example.test/bin","size":3,"digest":null,"state":"uploaded"}]}
    ;
    try std.testing.expectError(error.InvalidRelease, parseRelease(arena.allocator(), json, "fixture-x86_64-linux"));
}

test "install validates before replacing the current binary" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buffer);
    const dir_path = path_buffer[0..path_len];
    const old = "old binary\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "fysis", .data = old });

    const good = "#!/bin/sh\nprintf 'fysis 9.8.7\\n'\n";
    try install(std.testing.allocator, io, tmp.dir, dir_path, "fysis", good, "v9.8.7");
    var file = try tmp.dir.openFile(io, "fysis", .{});
    defer file.close(io);
    var buffer: [128]u8 = undefined;
    const count = try file.readPositionalAll(io, &buffer, 0);
    try std.testing.expectEqualStrings(good, buffer[0..count]);
}

test "install preserves the current binary when validation fails" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buffer);
    const dir_path = path_buffer[0..path_len];
    const old = "old binary\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "fysis", .data = old });

    const wrong = "#!/bin/sh\nprintf 'fysis 1.0.0\\n'\n";
    try std.testing.expectError(
        error.InvalidBinary,
        install(std.testing.allocator, io, tmp.dir, dir_path, "fysis", wrong, "v9.8.7"),
    );
    var file = try tmp.dir.openFile(io, "fysis", .{});
    defer file.close(io);
    var buffer: [128]u8 = undefined;
    const count = try file.readPositionalAll(io, &buffer, 0);
    try std.testing.expectEqualStrings(old, buffer[0..count]);
}
