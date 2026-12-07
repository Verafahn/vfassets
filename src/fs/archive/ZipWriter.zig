//! Zip archive writer used by the build-time packer.
//!
//! All entries are deflate-compressed. Zip64, encryption, and data descriptors
//! are not emitted, which keeps the resulting archives readable by the
//! library's minimal runtime reader as well as common zip tools.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Entry = @import("Input.zig").Entry;
const Source = @import("../Source.zig");
const flate = std.compress.flate;

const local_header_sig: u32 = 0x04034b50;
const central_header_sig: u32 = 0x02014b50;
const end_record_sig: u32 = 0x06054b50;
const deflate_method: u16 = 8;

const ZipWriter = @This();

/// Errors reported while writing zip archives.
pub const Error = Allocator.Error || error{
    FileTooBig,
    TooManyFiles,
    NameTooLong,
    InvalidPath,
};

const Record = struct {
    path: []const u8,
    crc32: u32,
    compressed_size: u32,
    uncompressed_size: u32,
    local_offset: u32,
};

/// Writes a complete zip archive into memory.
///
/// # Arguments
/// - `allocator`: allocator for the output and temporary compression buffers.
/// - `entries`: files to encode; paths must be relative and use `/`.
///
/// # Return
/// An owned zip archive buffer.
///
/// # Note
/// Every entry is deflate-compressed. Zip64, encryption, and data descriptors
/// are not emitted. Entries are written in caller-provided order.
pub fn write(allocator: Allocator, entries: []const Entry) Error![]u8 {
    if (entries.len > std.math.maxInt(u16)) return error.TooManyFiles;

    var output = try Io.Writer.Allocating.initCapacity(allocator, 4096);
    errdefer output.deinit();
    const writer = &output.writer;

    const records = try allocator.alloc(Record, entries.len);
    defer allocator.free(records);

    var offset: usize = 0;
    for (entries, 0..) |entry, index| {
        try validateEntry(entry);
        if (entry.data.len > std.math.maxInt(u32)) return error.FileTooBig;
        if (entry.path.len > std.math.maxInt(u16)) return error.NameTooLong;
        if (offset > std.math.maxInt(u32)) return error.FileTooBig;

        const compressed = try deflateRaw(allocator, entry.data);
        defer allocator.free(compressed);
        if (compressed.len > std.math.maxInt(u32)) return error.FileTooBig;

        const crc32 = std.hash.Crc32.hash(entry.data);
        records[index] = .{
            .path = entry.path,
            .crc32 = crc32,
            .compressed_size = @intCast(compressed.len),
            .uncompressed_size = @intCast(entry.data.len),
            .local_offset = @intCast(offset),
        };
        try writeLocalHeader(writer, entry.path, crc32, compressed.len, entry.data.len);
        try writeAll(writer, compressed);
        offset += 30 + entry.path.len + compressed.len;
    }

    const central_offset = offset;
    for (records) |record| {
        try writeCentralHeader(writer, record);
        offset += 46 + record.path.len;
    }
    const central_size = offset - central_offset;
    if (central_offset > std.math.maxInt(u32) or central_size > std.math.maxInt(u32))
        return error.FileTooBig;

    try writeEndRecord(writer, @intCast(entries.len), @intCast(central_size), @intCast(central_offset));
    return output.toOwnedSlice();
}

fn validateEntry(entry: Entry) Error!void {
    if (!Source.isSafePath(entry.path)) return error.InvalidPath;
    if (std.mem.findScalar(u8, entry.path, '\\') != null) return error.InvalidPath;
}

fn deflateRaw(allocator: Allocator, data: []const u8) Allocator.Error![]u8 {
    var output = try Io.Writer.Allocating.initCapacity(
        allocator,
        @max(data.len / 2 + 64, 64),
    );
    errdefer output.deinit();

    var window: [flate.max_window_len]u8 = undefined;
    var compressor = flate.Compress.init(&output.writer, &window, .raw, .default) catch
        return error.OutOfMemory;
    compressor.writer.writeAll(data) catch return error.OutOfMemory;
    compressor.finish() catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

fn writeLocalHeader(
    writer: *Io.Writer,
    path: []const u8,
    crc32: u32,
    compressed_size: usize,
    uncompressed_size: usize,
) Error!void {
    try writeInt(writer, u32, local_header_sig);
    try writeInt(writer, u16, 20); // version needed
    try writeInt(writer, u16, 0); // flags
    try writeInt(writer, u16, deflate_method);
    try writeInt(writer, u16, 0); // mod time
    try writeInt(writer, u16, 0); // mod date
    try writeInt(writer, u32, crc32);
    try writeInt(writer, u32, @intCast(compressed_size));
    try writeInt(writer, u32, @intCast(uncompressed_size));
    try writeInt(writer, u16, @intCast(path.len));
    try writeInt(writer, u16, 0); // extra length
    try writeAll(writer, path);
}

fn writeCentralHeader(writer: *Io.Writer, record: Record) Error!void {
    try writeInt(writer, u32, central_header_sig);
    try writeInt(writer, u16, 20); // version made by
    try writeInt(writer, u16, 20); // version needed
    try writeInt(writer, u16, 0); // flags
    try writeInt(writer, u16, deflate_method);
    try writeInt(writer, u16, 0); // mod time
    try writeInt(writer, u16, 0); // mod date
    try writeInt(writer, u32, record.crc32);
    try writeInt(writer, u32, record.compressed_size);
    try writeInt(writer, u32, record.uncompressed_size);
    try writeInt(writer, u16, @intCast(record.path.len));
    try writeInt(writer, u16, 0); // extra length
    try writeInt(writer, u16, 0); // comment length
    try writeInt(writer, u16, 0); // disk number
    try writeInt(writer, u16, 0); // internal attributes
    try writeInt(writer, u32, 0); // external attributes
    try writeInt(writer, u32, record.local_offset);
    try writeAll(writer, record.path);
}

fn writeEndRecord(
    writer: *Io.Writer,
    file_count: u16,
    central_size: u32,
    central_offset: u32,
) Error!void {
    try writeInt(writer, u32, end_record_sig);
    try writeInt(writer, u16, 0); // disk number
    try writeInt(writer, u16, 0); // central directory disk
    try writeInt(writer, u16, file_count);
    try writeInt(writer, u16, file_count);
    try writeInt(writer, u32, central_size);
    try writeInt(writer, u32, central_offset);
    try writeInt(writer, u16, 0); // comment length
}

fn writeInt(writer: *Io.Writer, comptime T: type, value: T) Error!void {
    writer.writeInt(T, value, .little) catch return error.OutOfMemory;
}

fn writeAll(writer: *Io.Writer, bytes: []const u8) Error!void {
    writer.writeAll(bytes) catch return error.OutOfMemory;
}

test "zip writer round trips through the archive reader" {
    const allocator = std.testing.allocator;
    const archive = @import("Zip.zig");

    const entries = [_]Entry{
        .{ .path = "hello.txt", .data = "hello from the writer" },
        .{ .path = "nested/data.bin", .data = "0123456789" },
        .{ .path = "empty.txt", .data = "" },
    };

    const bytes = try write(allocator, &entries);
    defer allocator.free(bytes);

    const source = try archive.create(allocator, try allocator.dupe(u8, bytes));
    defer source.deinit(std.testing.io, allocator);

    const hello = try source.read(std.testing.io, allocator, "hello.txt");
    defer allocator.free(hello);
    try std.testing.expectEqualStrings("hello from the writer", hello);

    const nested = try source.read(std.testing.io, allocator, "/nested/data.bin");
    defer allocator.free(nested);
    try std.testing.expectEqualStrings("0123456789", nested);

    const empty = try source.read(std.testing.io, allocator, "empty.txt");
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "zip writer rejects unsafe paths" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidPath,
        write(allocator, &.{.{ .path = "../escape.txt", .data = "no" }}),
    );
}
