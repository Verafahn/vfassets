//! In-memory byte source. Useful for tests, embedded assets, and for
//! composing archives before they are written to disk.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Source = @import("Source.zig");

const log = std.log.scoped(.@"vfassets:fs:memory");

const Memory = @This();

/// Allocator for the source and copied entries.
allocator: Allocator,
/// Copied entries keyed by path.
entries: std.StringHashMapUnmanaged([]u8) = .empty,

/// One embedded file served by a memory source.
pub const Entry = struct {
    /// Source-relative path of the entry.
    path: []const u8,
    /// Bytes returned when `path` is read.
    bytes: []const u8,
};

/// Errors reported while creating an in-memory source.
pub const CreateError = Allocator.Error || error{
    InvalidPath,
    DuplicatePath,
};

/// Creates a source that owns copies of all provided entries.
///
/// # Arguments
/// - `allocator`: allocator used for the source and all copies.
/// - `entries`: entries to copy into the source.
///
/// # Return
/// A source whose lifetime is controlled by `Source.deinit`.
///
/// # Note
/// The caller's entry buffers are copied and may be released immediately.
/// Paths must be relative and free of `.` or `..` components.
pub fn create(allocator: Allocator, entries: []const Entry) CreateError!Source {
    const self = try allocator.create(Memory);
    errdefer allocator.destroy(self);
    self.* = .{ .allocator = allocator };
    errdefer self.deinitOwned();

    for (entries) |entry| {
        if (!Source.isSafePath(entry.path)) {
            log.warn("refusing unsafe in-memory asset path '{s}'", .{entry.path});
            return error.InvalidPath;
        }

        const path = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(path);
        const bytes = try allocator.dupe(u8, entry.bytes);
        errdefer allocator.free(bytes);
        const result = try self.entries.getOrPut(allocator, path);
        if (result.found_existing) {
            log.warn("duplicate in-memory asset path '{s}'", .{entry.path});
            return error.DuplicatePath;
        }
        result.value_ptr.* = bytes;
    }

    return .{
        .ctx = self,
        .vtable = &.{
            .read = read,
            .deinit = deinit,
        },
    };
}

fn read(ctx: *anyopaque, io: Io, allocator: Allocator, path: []const u8) Source.ReadError![]u8 {
    _ = io;
    const self: *Memory = @ptrCast(@alignCast(ctx));
    const key = Source.normalizePath(path);
    const bytes = self.entries.get(key) orelse {
        log.debug("in-memory asset not found: '{s}'", .{path});
        return error.AssetNotFound;
    };
    log.debug("serving in-memory asset '{s}' ({d} bytes)", .{ path, bytes.len });
    return allocator.dupe(u8, bytes);
}

fn deinit(ctx: *anyopaque, io: Io, allocator: Allocator) void {
    _ = io;
    const self: *Memory = @ptrCast(@alignCast(ctx));
    self.deinitOwned();
    allocator.destroy(self);
}

fn deinitOwned(self: *Memory) void {
    var it = self.entries.iterator();
    while (it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.*);
    }
    self.entries.deinit(self.allocator);
}

test "memory source reads and copies bytes" {
    const allocator = std.testing.allocator;
    const source = try Memory.create(allocator, &.{
        .{ .path = "textures/player.png", .bytes = "pixels" },
        .{ .path = "data/table.txt", .bytes = "hello" },
    });
    defer source.deinit(std.testing.io, allocator);

    const bytes = try source.read(std.testing.io, allocator, "/textures/player.png");
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("pixels", bytes);
}

test "memory source reports missing assets" {
    const allocator = std.testing.allocator;
    const source = try Memory.create(allocator, &.{});
    defer source.deinit(std.testing.io, allocator);

    try std.testing.expectError(
        error.AssetNotFound,
        source.read(std.testing.io, allocator, "missing"),
    );
}
