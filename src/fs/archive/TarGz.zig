//! Gzip-compressed tar archive reader used by the byte stream layer.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Source = @import("../Source.zig");
const flate = std.compress.flate;

const log = std.log.scoped(.@"vfassets:fs:tar_gz");

/// Indexed tar.gz archive with owned entry data.
const Archive = @This();

/// Allocator for entry data and the index.
allocator: Allocator,
/// Owned file data keyed by normalized path.
entries: std.StringHashMapUnmanaged([]u8) = .empty,

/// Parse and decompression errors reported by the tar.gz reader.
pub const Error = error{
    ArchiveCorrupt,
    UnsupportedFormat,
} || Allocator.Error;

/// Parses a gzip-compressed tar stream.
///
/// # Arguments
/// - `allocator`: allocator for decompressed data and the entry index.
/// - `gzip_bytes`: complete gzip stream; ownership remains with the caller.
///
/// # Return
/// An archive index with an owned copy of every regular file.
pub fn init(allocator: Allocator, gzip_bytes: []const u8) Error!Archive {
    const tar_bytes = gunzip(allocator, gzip_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ArchiveCorrupt => return error.ArchiveCorrupt,
    };
    defer allocator.free(tar_bytes);

    var self: Archive = .{ .allocator = allocator };
    errdefer self.deinit();

    var input = Io.Reader.fixed(tar_bytes);
    const name_buffer = try allocator.alloc(u8, Io.Dir.max_path_bytes);
    defer allocator.free(name_buffer);
    const link_buffer = try allocator.alloc(u8, Io.Dir.max_path_bytes);
    defer allocator.free(link_buffer);

    var iterator = std.tar.Iterator.init(&input, .{
        .file_name_buffer = name_buffer,
        .link_name_buffer = link_buffer,
    });

    var file_count: usize = 0;
    while (true) {
        const file = iterator.next() catch |err| {
            log.warn("invalid tar stream: {s}", .{@errorName(err)});
            return error.ArchiveCorrupt;
        } orelse break;

        if (file.kind != .file) continue;
        if (file.size > std.math.maxInt(usize)) return error.ArchiveCorrupt;

        var output: Io.Writer.Allocating = .init(allocator);
        errdefer output.deinit();
        iterator.streamRemaining(file, &output.writer) catch |err| {
            return switch (err) {
                error.WriteFailed => error.OutOfMemory,
                error.ReadFailed, error.EndOfStream => error.ArchiveCorrupt,
            };
        };
        const data = try output.toOwnedSlice();
        errdefer allocator.free(data);

        const name = normalizeKey(allocator, file.name) catch |err| switch (err) {
            error.InvalidPath => {
                log.warn("refusing unsafe tar entry name '{s}'", .{file.name});
                allocator.free(data);
                continue;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        errdefer allocator.free(name);

        const result = try self.entries.getOrPut(allocator, name);
        if (result.found_existing) {
            log.warn("duplicate tar entry '{s}'", .{file.name});
            return error.ArchiveCorrupt;
        }
        result.value_ptr.* = data;
        file_count += 1;
    }

    // Reaching the zero blocks is the tar end marker. A truncated archive is
    // already reported by the iterator.
    log.debug("indexed {d} tar.gz entries", .{file_count});
    return self;
}

/// Releases the entry index and all owned entry data.
pub fn deinit(self: *Archive) void {
    var it = self.entries.iterator();
    while (it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.*);
    }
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

/// Copies a tar entry into an owned buffer.
///
/// # Arguments
/// - `allocator`: allocator for the returned bytes.
/// - `path`: archive-relative path.
///
/// # Return
/// A copy of the entry data.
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
    const data = self.entries.get(key) orelse {
        log.debug("tar.gz entry not found: '{s}'", .{path});
        return error.AssetNotFound;
    };
    log.debug("read '{s}' ({d} bytes) from tar.gz archive", .{ path, data.len });
    return allocator.dupe(u8, data);
}

fn gunzip(allocator: Allocator, compressed: []const u8) error{ OutOfMemory, ArchiveCorrupt }![]u8 {
    var input = Io.Reader.fixed(compressed);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress = flate.Decompress.init(&input, .gzip, &window);
    var output: Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();

    _ = decompress.reader.streamRemaining(&output.writer) catch |err| {
        if (decompress.err) |inner| {
            log.warn("gzip stream failed: {s}", .{@errorName(inner)});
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

/// Owns the parsed archive and exposes it as a `Source`.
const TarGz = struct {
    allocator: Allocator,
    archive: Archive,

    fn readSource(ctx: *anyopaque, io: Io, allocator: Allocator, path: []const u8) Source.ReadError![]u8 {
        _ = io;
        const self: *TarGz = @ptrCast(@alignCast(ctx));
        return self.archive.read(allocator, path);
    }

    fn deinitSource(ctx: *anyopaque, io: Io, allocator: Allocator) void {
        _ = io;
        const self: *TarGz = @ptrCast(@alignCast(ctx));
        self.archive.deinit();
        allocator.destroy(self);
    }
};

/// Creates a source from borrowed gzip-compressed tar bytes.
///
/// # Arguments
/// - `allocator`: allocator for the source and parsed entries.
/// - `gzip_bytes`: gzip stream that may be released after this call.
///
/// # Return
/// A source that serves copied tar entries.
pub fn create(allocator: Allocator, gzip_bytes: []const u8) Error!Source {
    var archive = try Archive.init(allocator, gzip_bytes);
    errdefer archive.deinit();
    const self = try allocator.create(TarGz);
    self.* = .{
        .allocator = allocator,
        .archive = archive,
    };
    return .{
        .ctx = self,
        .vtable = &.{
            .read = TarGz.readSource,
            .deinit = TarGz.deinitSource,
        },
    };
}

/// Errors reported while opening a tar.gz file.
pub const OpenError = Error || error{
    AssetNotFound,
    AccessDenied,
} || Io.Cancelable || Io.UnexpectedError;

/// Opens a `.tar.gz` archive relative to the current working directory.
///
/// # Arguments
/// - `io`: I/O implementation used to read the archive.
/// - `allocator`: allocator for the archive and source.
/// - `path`: absolute path or path relative to the current directory.
///
/// # Return
/// A source that serves tar entries.
pub fn open(io: Io, allocator: Allocator, path: []const u8) OpenError!Source {
    return openFromDir(io, allocator, Io.Dir.cwd(), path);
}

/// Opens a `.tar.gz` archive relative to `dir`.
///
/// # Arguments
/// - `io`: I/O implementation used to read the archive.
/// - `allocator`: allocator for the archive and source.
/// - `dir`: base directory for relative paths.
/// - `path`: absolute path or path relative to `dir`.
///
/// # Return
/// A source that serves tar entries.
pub fn openFromDir(io: Io, allocator: Allocator, dir: Io.Dir, path: []const u8) OpenError!Source {
    const gzip_bytes = readFileAll(io, allocator, dir, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir, error.IsDir => return error.AssetNotFound,
        error.AccessDenied, error.PermissionDenied => return error.AccessDenied,
        error.Canceled => return error.Canceled,
        else => return error.Unexpected,
    };
    defer allocator.free(gzip_bytes);
    return create(allocator, gzip_bytes);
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

test "tar.gz archive reads files" {
    const allocator = std.testing.allocator;

    const tar_bytes = try buildTar(allocator, &.{
        .{ .name = "lang/zh.txt", .data = "hello" },
        .{ .name = "lang/en.txt", .data = "world" },
    });
    defer allocator.free(tar_bytes);
    const gzip_bytes = try gzip(allocator, tar_bytes);
    defer allocator.free(gzip_bytes);

    const source = try create(allocator, gzip_bytes);
    defer source.deinit(std.testing.io, allocator);

    const zh = try source.read(std.testing.io, allocator, "lang/zh.txt");
    defer allocator.free(zh);
    try std.testing.expectEqualStrings("hello", zh);

    const en = try source.read(std.testing.io, allocator, "/lang/en.txt");
    defer allocator.free(en);
    try std.testing.expectEqualStrings("world", en);

    try std.testing.expectError(
        error.AssetNotFound,
        source.read(std.testing.io, allocator, "lang/fr.txt"),
    );
}

const TestFile = struct { name: []const u8, data: []const u8 };

fn buildTar(allocator: Allocator, files: []const TestFile) ![]u8 {
    var output: Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    var writer: std.tar.Writer = .{ .underlying_writer = &output.writer };
    for (files) |file| {
        try writer.writeFileBytes(file.name, file.data, .{ .mtime = 0 });
    }
    try writer.finishPedantically();
    return output.toOwnedSlice();
}

fn gzip(allocator: Allocator, bytes: []const u8) ![]u8 {
    var output = try Io.Writer.Allocating.initCapacity(allocator, 4096);
    errdefer output.deinit();
    var window: [flate.max_window_len]u8 = undefined;
    var compress = try flate.Compress.init(&output.writer, &window, .gzip, .default);
    try compress.writer.writeAll(bytes);
    try compress.finish();
    return output.toOwnedSlice();
}
