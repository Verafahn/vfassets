//! Tar and tar.gz writers used by the build-time packer.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Entry = @import("Input.zig").Entry;
const Source = @import("../Source.zig");
const flate = std.compress.flate;

const TarGzWriter = @This();

/// Errors reported while writing tar archives.
pub const Error = Allocator.Error || error{
    NameTooLong,
    InvalidPath,
};

/// Writes an uncompressed POSIX tar archive into memory.
///
/// # Arguments
/// - `allocator`: allocator for the output buffer.
/// - `entries`: files to encode; paths must be relative and use `/`.
///
/// # Return
/// An owned tar archive buffer.
pub fn tar(allocator: Allocator, entries: []const Entry) Error![]u8 {
    var output = try Io.Writer.Allocating.initCapacity(allocator, 4096);
    errdefer output.deinit();

    var writer: std.tar.Writer = .{ .underlying_writer = &output.writer };
    for (entries) |entry| {
        try validateEntry(entry);
        writer.writeFileBytes(entry.path, entry.data, .{
            .mode = 0o644,
            .mtime = 0,
        }) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.NameTooLong => return error.NameTooLong,
            error.OctalOverflow => return error.NameTooLong,
        };
    }
    writer.finishPedantically() catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

/// Compresses bytes as a gzip stream into memory.
///
/// # Arguments
/// - `allocator`: allocator for the output and compression buffers.
/// - `data`: bytes to compress.
///
/// # Return
/// An owned gzip stream buffer.
pub fn gzip(allocator: Allocator, data: []const u8) Allocator.Error![]u8 {
    var output = try Io.Writer.Allocating.initCapacity(
        allocator,
        @max(data.len / 2 + 64, 64),
    );
    errdefer output.deinit();

    var window: [flate.max_window_len]u8 = undefined;
    var compressor = flate.Compress.init(&output.writer, &window, .gzip, .default) catch
        return error.OutOfMemory;
    compressor.writer.writeAll(data) catch return error.OutOfMemory;
    compressor.finish() catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

/// Writes a gzip-compressed tar archive into memory.
///
/// # Arguments
/// - `allocator`: allocator for intermediate tar bytes and the output.
/// - `entries`: files to encode; paths must be relative and use `/`.
///
/// # Return
/// An owned tar.gz buffer.
pub fn tarGz(allocator: Allocator, entries: []const Entry) Error![]u8 {
    const tar_bytes = try tar(allocator, entries);
    defer allocator.free(tar_bytes);
    return gzip(allocator, tar_bytes);
}

fn validateEntry(entry: Entry) Error!void {
    if (!Source.isSafePath(entry.path)) return error.InvalidPath;
    if (std.mem.findScalar(u8, entry.path, '\\') != null) return error.InvalidPath;
}

test "tar.gz writer round trips through the archive reader" {
    const allocator = std.testing.allocator;
    const archive = @import("TarGz.zig");

    const entries = [_]Entry{
        .{ .path = "texts/hello.txt", .data = "hello tar" },
        .{ .path = "nested/empty.txt", .data = "" },
    };

    const bytes = try tarGz(allocator, &entries);
    defer allocator.free(bytes);

    const source = try archive.create(allocator, bytes);
    defer source.deinit(std.testing.io, allocator);

    const hello = try source.read(std.testing.io, allocator, "/texts/hello.txt");
    defer allocator.free(hello);
    try std.testing.expectEqualStrings("hello tar", hello);

    const empty = try source.read(std.testing.io, allocator, "nested/empty.txt");
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "tar writer rejects unsafe paths" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidPath,
        tar(allocator, &.{.{ .path = "/absolute.txt", .data = "no" }}),
    );
}
