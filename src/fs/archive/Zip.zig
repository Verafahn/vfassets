//! Minimal zip archive reader used by the byte stream layer.
//!
//! Supported features:
//!   * stored and deflate-compressed entries
//!   * standard (non-zip64) archives without encryption
//!   * CRC-32 verification
//!
//! The archive index is parsed once; entry contents are decoded on demand.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Source = @import("../Source.zig");
const flate = std.compress.flate;

const log = std.log.scoped(.@"vfassets:fs:zip");

const end_record_sig: u32 = 0x06054b50;
const end_record_magic = [_]u8{ 0x50, 0x4b, 0x05, 0x06 };
const central_header_sig: u32 = 0x02014b50;
const local_header_sig: u32 = 0x04034b50;

/// Indexed zip archive over bytes owned by the caller.
const Archive = @This();

/// Allocator for the entry index and owned names.
allocator: Allocator,
/// Complete archive bytes borrowed from the caller.
bytes: []const u8,
/// Entry metadata keyed by normalized path.
entries: std.StringHashMapUnmanaged(Entry) = .empty,

/// Parse and decode errors reported by the zip reader.
pub const Error = error{
    ArchiveCorrupt,
    UnsupportedFormat,
} || Allocator.Error;

/// Compression method for a zip entry.
pub const Method = enum(u16) {
    /// Bytes are stored without compression.
    store = 0,
    /// Bytes are deflate-compressed.
    deflate = 8,
    _,
};

/// Indexed metadata for one archive entry.
pub const Entry = struct {
    /// Compression method recorded in the central directory.
    method: Method,
    /// CRC-32 of the uncompressed bytes.
    crc32: u32,
    /// Number of compressed bytes in the archive.
    compressed_size: usize,
    /// Expected number of uncompressed bytes.
    uncompressed_size: usize,
    /// Offset of the first compressed byte in the archive buffer.
    data_offset: usize,
};

/// Parses the zip central directory and validates entry metadata.
///
/// # Arguments
/// - `allocator`: allocator for the entry index and owned entry names.
/// - `bytes`: complete zip archive; the caller keeps ownership.
///
/// # Return
/// An archive index backed by `bytes`.
///
/// # Note
/// `deinit` must be called before `bytes` is released.
pub fn init(allocator: Allocator, bytes: []const u8) Error!Archive {
    var self: Archive = .{
        .allocator = allocator,
        .bytes = bytes,
    };
    errdefer self.deinit();

    const end_offset = findEndRecord(bytes) orelse {
        log.warn("zip end-of-central-directory record not found", .{});
        return error.ArchiveCorrupt;
    };
    if (end_offset + 22 > bytes.len) return error.ArchiveCorrupt;

    const disk_number = std.mem.readInt(u16, bytes[end_offset + 4 ..][0..2], .little);
    const cd_disk_number = std.mem.readInt(u16, bytes[end_offset + 6 ..][0..2], .little);
    const entries_on_disk = std.mem.readInt(u16, bytes[end_offset + 8 ..][0..2], .little);
    const entry_count = std.mem.readInt(u16, bytes[end_offset + 10 ..][0..2], .little);
    const cd_size = std.mem.readInt(u32, bytes[end_offset + 12 ..][0..4], .little);
    const cd_offset = std.mem.readInt(u32, bytes[end_offset + 16 ..][0..4], .little);

    if (disk_number != 0 or cd_disk_number != 0 or entries_on_disk != entry_count) {
        log.warn("multi-disk zip archives are not supported", .{});
        return error.UnsupportedFormat;
    }
    if (entry_count == std.math.maxInt(u16) or
        cd_size == std.math.maxInt(u32) or
        cd_offset == std.math.maxInt(u32))
    {
        log.warn("zip64 archives are not supported", .{});
        return error.UnsupportedFormat;
    }
    if (@as(u64, cd_offset) + cd_size > bytes.len) return error.ArchiveCorrupt;

    var index: u32 = 0;
    var pos: usize = cd_offset;
    while (index < entry_count) : (index += 1) {
        if (pos + 46 > bytes.len) return error.ArchiveCorrupt;
        if (std.mem.readInt(u32, bytes[pos..][0..4], .little) != central_header_sig) {
            log.warn("invalid zip central directory header at offset {d}", .{pos});
            return error.ArchiveCorrupt;
        }

        const flags = std.mem.readInt(u16, bytes[pos + 8 ..][0..2], .little);
        if (flags & 0x1 != 0) {
            log.warn("encrypted zip entries are not supported", .{});
            return error.UnsupportedFormat;
        }

        const method: Method = @fromBackingInt(@intCast(std.mem.readInt(u16, bytes[pos + 10 ..][0..2], .little)));
        const crc32 = std.mem.readInt(u32, bytes[pos + 16 ..][0..4], .little);
        const compressed_size = std.mem.readInt(u32, bytes[pos + 20 ..][0..4], .little);
        const uncompressed_size = std.mem.readInt(u32, bytes[pos + 24 ..][0..4], .little);
        const name_len = std.mem.readInt(u16, bytes[pos + 28 ..][0..2], .little);
        const extra_len = std.mem.readInt(u16, bytes[pos + 30 ..][0..2], .little);
        const comment_len = std.mem.readInt(u16, bytes[pos + 32 ..][0..2], .little);
        const local_offset = std.mem.readInt(u32, bytes[pos + 42 ..][0..4], .little);

        const record_len: usize = 46 + name_len + extra_len + comment_len;
        if (pos + record_len > bytes.len) return error.ArchiveCorrupt;
        const raw_name = bytes[pos + 46 ..][0..name_len];

        // Directory entries are common in archives produced by generic zip
        // tools. They carry no bytes and are not addressable assets.
        if (raw_name.len == 0) return error.ArchiveCorrupt;
        if (raw_name[raw_name.len - 1] == '/' or raw_name[raw_name.len - 1] == '\\') {
            pos += record_len;
            continue;
        }

        if (compressed_size == std.math.maxInt(u32) or
            uncompressed_size == std.math.maxInt(u32) or
            local_offset == std.math.maxInt(u32))
        {
            log.warn("zip64 entry '{s}' is not supported", .{raw_name});
            return error.UnsupportedFormat;
        }

        pos += record_len;

        const name = normalizeKey(allocator, raw_name) catch |err| switch (err) {
            error.InvalidPath => {
                log.warn("refusing unsafe zip entry name '{s}'", .{raw_name});
                return error.ArchiveCorrupt;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        errdefer allocator.free(name);

        const data_offset = parseLocalHeader(bytes, local_offset) catch |err| {
            log.warn("invalid local zip header for '{s}'", .{raw_name});
            return err;
        };
        if (data_offset + compressed_size > bytes.len) return error.ArchiveCorrupt;

        switch (method) {
            .store => {
                if (compressed_size != uncompressed_size) return error.ArchiveCorrupt;
            },
            .deflate => {},
            else => {
                log.warn("unsupported zip compression method {d} for '{s}'", .{
                    @backingInt(method),
                    raw_name,
                });
                return error.UnsupportedFormat;
            },
        }

        const result = try self.entries.getOrPut(allocator, name);
        if (result.found_existing) {
            log.warn("duplicate zip entry '{s}'", .{raw_name});
            return error.ArchiveCorrupt;
        }
        result.value_ptr.* = .{
            .method = method,
            .crc32 = crc32,
            .compressed_size = compressed_size,
            .uncompressed_size = uncompressed_size,
            .data_offset = data_offset,
        };
    }

    log.debug("indexed {d} zip entries", .{entry_count});
    return self;
}

/// Releases the entry index.
pub fn deinit(self: *Archive) void {
    var it = self.entries.iterator();
    while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
    self.entries.deinit(self.allocator);
    self.* = undefined;
}

/// Returns whether `path` addresses a file entry.
///
/// # Arguments
/// - `path`: archive-relative path.
///
/// # Return
/// `true` when a matching file entry exists.
pub fn contains(self: *const Archive, path: []const u8) bool {
    const clean = Source.normalizePath(path);
    const key = normalizeKey(self.allocator, clean) catch return false;
    defer self.allocator.free(key);
    return self.entries.contains(key);
}

/// Decodes a zip entry into an owned buffer.
///
/// # Arguments
/// - `allocator`: allocator for the returned bytes.
/// - `path`: archive-relative path.
///
/// # Return
/// The uncompressed bytes, verified against the recorded size and CRC-32.
///
/// # Note
/// The caller owns and frees the returned buffer.
pub fn read(self: *const Archive, allocator: Allocator, path: []const u8) Source.ReadError![]u8 {
    const clean = Source.normalizePath(path);
    const key = normalizeKey(allocator, clean) catch |err| switch (err) {
        error.InvalidPath => return error.AssetNotFound,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer allocator.free(key);
    const entry = self.entries.get(key) orelse {
        log.debug("zip entry not found: '{s}'", .{path});
        return error.AssetNotFound;
    };

    const compressed = self.bytes[entry.data_offset..][0..entry.compressed_size];
    const bytes = switch (entry.method) {
        .store => try allocator.dupe(u8, compressed),
        .deflate => try inflateRaw(allocator, compressed),
        else => return error.UnsupportedFormat,
    };
    errdefer allocator.free(bytes);

    if (bytes.len != entry.uncompressed_size) {
        log.warn("zip entry '{s}' size mismatch: expected {d}, got {d}", .{
            path,
            entry.uncompressed_size,
            bytes.len,
        });
        return error.ArchiveCorrupt;
    }
    if (std.hash.Crc32.hash(bytes) != entry.crc32) {
        log.warn("zip entry '{s}' failed CRC-32 verification", .{path});
        return error.ArchiveCorrupt;
    }

    log.debug("read '{s}' ({d} bytes) from zip archive", .{ path, bytes.len });
    return bytes;
}

fn findEndRecord(bytes: []const u8) ?usize {
    if (bytes.len < 22) return null;
    const search_start = if (bytes.len > 22 + std.math.maxInt(u16))
        bytes.len - (22 + std.math.maxInt(u16))
    else
        0;
    const tail = bytes[search_start..];
    const found = std.mem.findLast(u8, tail, &end_record_magic) orelse return null;
    return search_start + found;
}

fn parseLocalHeader(bytes: []const u8, local_offset: u32) Error!usize {
    const offset: usize = local_offset;
    if (offset + 30 > bytes.len) return error.ArchiveCorrupt;
    if (std.mem.readInt(u32, bytes[offset..][0..4], .little) != local_header_sig)
        return error.ArchiveCorrupt;
    const flags = std.mem.readInt(u16, bytes[offset + 6 ..][0..2], .little);
    if (flags & 0x1 != 0) return error.UnsupportedFormat;
    const name_len = std.mem.readInt(u16, bytes[offset + 26 ..][0..2], .little);
    const extra_len = std.mem.readInt(u16, bytes[offset + 28 ..][0..2], .little);
    const data_offset = offset + 30 + name_len + extra_len;
    if (data_offset > bytes.len) return error.ArchiveCorrupt;
    return data_offset;
}

fn inflateRaw(allocator: Allocator, compressed: []const u8) error{ OutOfMemory, ArchiveCorrupt }![]u8 {
    var input = Io.Reader.fixed(compressed);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress = flate.Decompress.init(&input, .raw, &window);
    var output: Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();

    _ = decompress.reader.streamRemaining(&output.writer) catch |err| {
        if (decompress.err) |inner| {
            log.warn("deflate stream failed: {s}", .{@errorName(inner)});
        }
        return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => error.ArchiveCorrupt,
        };
    };
    return output.toOwnedSlice();
}

const PathError = error{InvalidPath};

fn normalizeKey(allocator: Allocator, raw: []const u8) (PathError || Allocator.Error)![]u8 {
    if (!Source.isSafePath(raw)) return error.InvalidPath;

    const buffer = try allocator.alloc(u8, raw.len);
    errdefer allocator.free(buffer);
    var len: usize = 0;
    for (raw) |c| {
        const ch: u8 = if (c == '\\') '/' else c;
        if (ch == '/') {
            if (len == 0 or buffer[len - 1] == '/') continue;
        }
        buffer[len] = ch;
        len += 1;
    }
    if (len == 0 or buffer[len - 1] == '/') return error.InvalidPath;
    if (len == buffer.len) return buffer;
    return allocator.realloc(buffer, len);
}

/// Owns archive bytes and exposes them as a `Source`.
const Zip = struct {
    allocator: Allocator,
    bytes: []u8,
    archive: Archive,

    fn readSource(ctx: *anyopaque, io: Io, allocator: Allocator, path: []const u8) Source.ReadError![]u8 {
        _ = io;
        const self: *Zip = @ptrCast(@alignCast(ctx));
        return self.archive.read(allocator, path);
    }

    fn deinitSource(ctx: *anyopaque, io: Io, allocator: Allocator) void {
        _ = io;
        const self: *Zip = @ptrCast(@alignCast(ctx));
        self.archive.deinit();
        allocator.free(self.bytes);
        allocator.destroy(self);
    }
};

/// Errors reported while creating a zip source.
pub const CreateError = Error;

/// Creates a source from the entire contents of a zip archive.
///
/// # Arguments
/// - `allocator`: allocator for the source and entry index.
/// - `bytes`: complete zip archive.
///
/// # Return
/// A source that serves decompressed entries.
///
/// # Note
/// Takes ownership of `bytes` even when an error is returned.
pub fn create(allocator: Allocator, bytes: []u8) CreateError!Source {
    errdefer allocator.free(bytes);
    var archive = try Archive.init(allocator, bytes);
    errdefer archive.deinit();
    const self = try allocator.create(Zip);
    self.* = .{
        .allocator = allocator,
        .bytes = bytes,
        .archive = archive,
    };
    return .{
        .ctx = self,
        .vtable = &.{
            .read = Zip.readSource,
            .deinit = Zip.deinitSource,
        },
    };
}

/// Errors reported while opening a zip file.
pub const OpenError = CreateError || error{
    AssetNotFound,
    AccessDenied,
} || Io.Cancelable || Io.UnexpectedError;

/// Opens a zip archive relative to the current working directory.
///
/// # Arguments
/// - `io`: I/O implementation used to read the archive.
/// - `allocator`: allocator for the archive and source.
/// - `path`: absolute path or path relative to the current directory.
///
/// # Return
/// A source that serves decompressed entries.
pub fn open(io: Io, allocator: Allocator, path: []const u8) OpenError!Source {
    return openFromDir(io, allocator, Io.Dir.cwd(), path);
}

/// Opens a zip archive relative to `dir`.
///
/// # Arguments
/// - `io`: I/O implementation used to read the archive.
/// - `allocator`: allocator for the archive and source.
/// - `dir`: base directory for relative paths.
/// - `path`: absolute path or path relative to `dir`.
///
/// # Return
/// A source that serves decompressed entries.
pub fn openFromDir(io: Io, allocator: Allocator, dir: Io.Dir, path: []const u8) OpenError!Source {
    const bytes = readFileAll(io, allocator, dir, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir, error.IsDir => return error.AssetNotFound,
        error.AccessDenied, error.PermissionDenied => return error.AccessDenied,
        error.Canceled => return error.Canceled,
        else => return error.Unexpected,
    };
    return create(allocator, bytes);
}

fn readFileAll(io: Io, allocator: Allocator, dir: Io.Dir, path: []const u8) ![]u8 {
    const file = if (std.fs.path.isAbsolute(path))
        try Io.Dir.openFileAbsolute(io, path, .{})
    else
        try dir.openFile(io, path, .{});
    defer file.close(io);

    const len = try file.length(io);
    if (len > std.math.maxInt(usize)) return error.FileTooBig;
    const bytes = try allocator.alloc(u8, @intCast(len));
    errdefer allocator.free(bytes);
    const read_len = try file.readPositionalAll(io, bytes, 0);
    if (read_len != bytes.len) return error.Unexpected;
    return bytes;
}

test "zip archive reads stored entries and verifies crc" {
    const allocator = std.testing.allocator;
    const payload = "hello from a zip file";
    const archive_bytes = try buildStoreZip(allocator, "textures/hello.txt", payload);
    defer allocator.free(archive_bytes);

    const source = try create(allocator, try allocator.dupe(u8, archive_bytes));
    defer source.deinit(std.testing.io, allocator);

    const bytes = try source.read(std.testing.io, allocator, "/textures/hello.txt");
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings(payload, bytes);

    try std.testing.expectError(
        error.AssetNotFound,
        source.read(std.testing.io, allocator, "missing.txt"),
    );
}

test "zip archive ignores directory entries" {
    const allocator = std.testing.allocator;
    const archive_bytes = try buildStoreZip(allocator, "folder/", "");
    defer allocator.free(archive_bytes);

    const source = try create(allocator, try allocator.dupe(u8, archive_bytes));
    defer source.deinit(std.testing.io, allocator);

    try std.testing.expectError(
        error.AssetNotFound,
        source.read(std.testing.io, allocator, "folder/"),
    );
}

test "zip archive rejects a corrupted crc" {
    const allocator = std.testing.allocator;
    const archive_bytes = try buildStoreZip(allocator, "a.txt", "content");
    defer allocator.free(archive_bytes);

    const bytes = try allocator.dupe(u8, archive_bytes);
    defer allocator.free(bytes);
    bytes[30 + "a.txt".len] ^= 0xff;
    const corrupted = try create(allocator, try allocator.dupe(u8, bytes));
    defer corrupted.deinit(std.testing.io, allocator);

    try std.testing.expectError(
        error.ArchiveCorrupt,
        corrupted.read(std.testing.io, allocator, "a.txt"),
    );
}

fn buildStoreZip(allocator: Allocator, name: []const u8, data: []const u8) ![]u8 {
    const crc = std.hash.Crc32.hash(data);
    const local_len = 30 + name.len + data.len;
    const central_len = 46 + name.len;
    const total = local_len + central_len + 22;
    const bytes = try allocator.alloc(u8, total);
    @memset(bytes, 0);

    var pos: usize = 0;
    std.mem.writeInt(u32, bytes[pos..][0..4], local_header_sig, .little);
    std.mem.writeInt(u16, bytes[pos + 4 ..][0..2], 20, .little);
    std.mem.writeInt(u16, bytes[pos + 6 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 8 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 10 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 12 ..][0..2], 0, .little);
    std.mem.writeInt(u32, bytes[pos + 14 ..][0..4], crc, .little);
    std.mem.writeInt(u32, bytes[pos + 18 ..][0..4], @intCast(data.len), .little);
    std.mem.writeInt(u32, bytes[pos + 22 ..][0..4], @intCast(data.len), .little);
    std.mem.writeInt(u16, bytes[pos + 26 ..][0..2], @intCast(name.len), .little);
    std.mem.writeInt(u16, bytes[pos + 28 ..][0..2], 0, .little);
    pos += 30;
    @memcpy(bytes[pos..][0..name.len], name);
    pos += name.len;
    @memcpy(bytes[pos..][0..data.len], data);
    pos += data.len;

    const cd_offset = pos;
    std.mem.writeInt(u32, bytes[pos..][0..4], central_header_sig, .little);
    std.mem.writeInt(u16, bytes[pos + 4 ..][0..2], 20, .little);
    std.mem.writeInt(u16, bytes[pos + 6 ..][0..2], 20, .little);
    std.mem.writeInt(u16, bytes[pos + 8 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 10 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 12 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 14 ..][0..2], 0, .little);
    std.mem.writeInt(u32, bytes[pos + 16 ..][0..4], crc, .little);
    std.mem.writeInt(u32, bytes[pos + 20 ..][0..4], @intCast(data.len), .little);
    std.mem.writeInt(u32, bytes[pos + 24 ..][0..4], @intCast(data.len), .little);
    std.mem.writeInt(u16, bytes[pos + 28 ..][0..2], @intCast(name.len), .little);
    std.mem.writeInt(u16, bytes[pos + 30 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 32 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 34 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 36 ..][0..2], 0, .little);
    std.mem.writeInt(u32, bytes[pos + 38 ..][0..4], 0, .little);
    std.mem.writeInt(u32, bytes[pos + 42 ..][0..4], 0, .little);
    pos += 46;
    @memcpy(bytes[pos..][0..name.len], name);
    pos += name.len;

    std.mem.writeInt(u32, bytes[pos..][0..4], end_record_sig, .little);
    std.mem.writeInt(u16, bytes[pos + 4 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 6 ..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[pos + 8 ..][0..2], 1, .little);
    std.mem.writeInt(u16, bytes[pos + 10 ..][0..2], 1, .little);
    std.mem.writeInt(u32, bytes[pos + 12 ..][0..4], @intCast(central_len), .little);
    std.mem.writeInt(u32, bytes[pos + 16 ..][0..4], @intCast(cd_offset), .little);
    std.mem.writeInt(u16, bytes[pos + 20 ..][0..2], 0, .little);

    return bytes;
}
