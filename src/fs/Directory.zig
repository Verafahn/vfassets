//! Directory-backed byte source. All file system work goes through `std.Io`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Source = @import("Source.zig");

const log = std.log.scoped(.@"vfassets:fs:directory");

const Directory = @This();

dir: Io.Dir,
close_dir: bool,

/// Creates a source backed by an open directory.
///
/// # Arguments
/// - `allocator`: allocator for the source context.
/// - `dir`: directory handle used for all reads.
/// - `close_dir`: whether source deinit closes `dir`.
///
/// # Return
/// A source whose lifetime is controlled by `Source.deinit`.
///
/// # Note
/// Ownership of `dir` transfers to the source only when this function
/// succeeds. On failure the caller remains responsible for closing it.
pub fn create(allocator: Allocator, dir: Io.Dir, close_dir: bool) Allocator.Error!Source {
    const self = try allocator.create(Directory);
    self.* = .{
        .dir = dir,
        .close_dir = close_dir,
    };
    return .{
        .ctx = self,
        .vtable = &.{
            .read = read,
            .deinit = deinit,
        },
    };
}

fn read(ctx: *anyopaque, io: Io, allocator: Allocator, path: []const u8) Source.ReadError![]u8 {
    const self: *Directory = @ptrCast(@alignCast(ctx));
    const clean_path = Source.normalizePath(path);
    if (clean_path.len == 0 or !Source.isSafePath(clean_path)) {
        log.warn("refusing unsafe directory asset path '{s}'", .{path});
        return error.AssetNotFound;
    }

    var allocated_path: ?[]u8 = null;
    defer if (allocated_path) |native_path| allocator.free(native_path);
    const native_path = if (std.fs.path.sep == '/') clean_path else blk: {
        const copy = try allocator.alloc(u8, clean_path.len);
        for (clean_path, 0..) |c, i| {
            copy[i] = if (c == '/' or c == '\\') std.fs.path.sep else c;
        }
        allocated_path = copy;
        break :blk copy;
    };

    const file = self.dir.openFile(io, native_path, .{}) catch |err| {
        log.debug("open failed for '{s}': {s}", .{ path, @errorName(err) });
        return mapOpenError(err);
    };
    defer file.close(io);

    const len = file.length(io) catch |err| {
        log.warn("length failed for '{s}': {s}", .{ path, @errorName(err) });
        return mapFileError(err);
    };
    if (len > std.math.maxInt(usize)) {
        log.warn("asset '{s}' is too large for this platform", .{path});
        return error.Unexpected;
    }

    const bytes = try allocator.alloc(u8, @intCast(len));
    errdefer allocator.free(bytes);

    const read_len = file.readPositionalAll(io, bytes, 0) catch |err| {
        log.warn("read failed for '{s}': {s}", .{ path, @errorName(err) });
        return mapFileError(err);
    };
    if (read_len != bytes.len) {
        log.warn("short read for '{s}': expected {d}, got {d}", .{ path, bytes.len, read_len });
        return error.Unexpected;
    }

    log.debug("read '{s}' ({d} bytes) from directory source", .{ path, bytes.len });
    return bytes;
}

fn deinit(ctx: *anyopaque, io: Io, allocator: Allocator) void {
    const self: *Directory = @ptrCast(@alignCast(ctx));
    if (self.close_dir) self.dir.close(io);
    allocator.destroy(self);
}

fn mapOpenError(err: anyerror) Source.ReadError {
    return switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir => error.AssetNotFound,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}

fn mapFileError(err: anyerror) Source.ReadError {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}

test "directory source reads files through std.Io" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "textures");
    const file = try tmp.dir.createFile(io, "textures/player.png", .{});
    try file.writeStreamingAll(io, "pixel data");
    file.close(io);

    const source = try Directory.create(allocator, tmp.dir, false);
    defer source.deinit(io, allocator);

    const bytes = try source.read(io, allocator, "/textures/player.png");
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("pixel data", bytes);
}

test "directory source reports missing files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const source = try Directory.create(allocator, tmp.dir, false);
    defer source.deinit(io, allocator);

    try std.testing.expectError(
        error.AssetNotFound,
        source.read(io, allocator, "missing.bin"),
    );
}
