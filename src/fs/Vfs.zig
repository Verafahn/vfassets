//! Virtual file system: mounts byte sources at string prefixes and resolves
//! logical asset paths to the most specific mount.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Source = @import("Source.zig");

const log = std.log.scoped(.@"vfassets:fs:vfs");

const Vfs = @This();

/// Allocator for mounts and resolved data.
allocator: Allocator,
/// Mounted sources keyed by normalized prefix.
mounts: std.ArrayListUnmanaged(Mount) = .empty,

/// A source mounted at a normalized prefix.
pub const Mount = struct {
    /// Normalized prefix without leading or trailing separators.
    prefix: []u8,
    /// Source serving paths below `prefix`.
    source: Source,
};

/// Creates an empty virtual file system.
///
/// # Arguments
/// - `allocator`: allocator for mounts and resolved data.
pub fn init(allocator: Allocator) Vfs {
    return .{ .allocator = allocator };
}

/// Releases every mounted source and the mount list.
///
/// # Arguments
/// - `io`: I/O implementation passed to source deinit.
pub fn deinit(self: *Vfs, io: Io) void {
    for (self.mounts.items) |mounted| {
        self.allocator.free(mounted.prefix);
        mounted.source.deinit(io, self.allocator);
    }
    self.mounts.deinit(self.allocator);
    self.* = undefined;
}

/// Mounts `source` at `prefix`. An empty prefix mounts at the root.
///
/// # Arguments
/// - `prefix`: logical prefix; empty means the root.
/// - `source`: byte source to mount.
///
/// # Note
/// The VFS takes ownership of `source` on success. Configure mounts before
/// concurrent reads; mounting and unmounting are not synchronized with `read`.
/// A later mount at the same prefix takes precedence over earlier mounts.
pub fn mount(self: *Vfs, prefix: []const u8, source: Source) Allocator.Error!void {
    const normalized = try normalizePrefix(self.allocator, prefix);
    errdefer self.allocator.free(normalized);
    try self.mounts.append(self.allocator, .{
        .prefix = normalized,
        .source = source,
    });
    log.debug("mounted source at prefix '{s}'", .{normalized});
}

/// Resolves an asset path through the longest matching mount.
///
/// # Arguments
/// - `io`: I/O implementation used by the selected source.
/// - `allocator`: allocator for the returned buffer.
/// - `path`: logical path to read.
///
/// # Return
/// An owned buffer that the caller must free with `allocator`.
///
pub fn read(self: *Vfs, io: Io, allocator: Allocator, path: []const u8) Source.ReadError![]u8 {
    const clean_path = Source.normalizePath(path);
    if (clean_path.len == 0) return error.AssetNotFound;

    var best: ?*const Mount = null;
    for (self.mounts.items) |*mounted| {
        if (!mountMatches(mounted.prefix, clean_path)) continue;
        if (best == null or mounted.prefix.len >= best.?.prefix.len)
            best = mounted;
    }

    const resolved = best orelse {
        log.debug("no mount matches asset '{s}'", .{path});
        return error.AssetNotFound;
    };
    const sub_path = if (resolved.prefix.len == 0)
        clean_path
    else
        std.mem.trimStart(u8, clean_path[resolved.prefix.len..], "/");
    log.debug("resolved '{s}' through prefix '{s}' as '{s}'", .{
        path,
        resolved.prefix,
        sub_path,
    });
    return resolved.source.read(io, allocator, sub_path);
}

fn mountMatches(prefix: []const u8, path: []const u8) bool {
    if (prefix.len == 0) return true;
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return path.len == prefix.len or path[prefix.len] == '/';
}

fn normalizePrefix(allocator: Allocator, prefix: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, prefix, "/\\");
    if (trimmed.len == 0) return allocator.dupe(u8, "");

    const result = try allocator.alloc(u8, trimmed.len);
    for (trimmed, 0..) |c, i| {
        result[i] = if (c == '\\') '/' else c;
    }
    return result;
}

test "vfs prefers the most specific mount" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var vfs = Vfs.init(allocator);
    defer vfs.deinit(io);

    const root = try @import("Memory.zig").create(allocator, &.{
        .{ .path = "textures/player.png", .bytes = "root-player" },
        .{ .path = "textures/ui/button.png", .bytes = "root-button" },
    });
    try vfs.mount("", root);

    const mod = try @import("Memory.zig").create(allocator, &.{
        .{ .path = "ui/button.png", .bytes = "mod-button" },
    });
    try vfs.mount("/mod/", mod);

    const root_bytes = try vfs.read(io, allocator, "textures/player.png");
    defer allocator.free(root_bytes);
    try std.testing.expectEqualStrings("root-player", root_bytes);

    const mod_bytes = try vfs.read(io, allocator, "mod/ui/button.png");
    defer allocator.free(mod_bytes);
    try std.testing.expectEqualStrings("mod-button", mod_bytes);

    const fallback_bytes = try vfs.read(io, allocator, "textures/ui/button.png");
    defer allocator.free(fallback_bytes);
    try std.testing.expectEqualStrings("root-button", fallback_bytes);
}

test "later mounts override equal prefixes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var vfs = Vfs.init(allocator);
    defer vfs.deinit(io);

    try vfs.mount("", try @import("Memory.zig").create(allocator, &.{
        .{ .path = "a.txt", .bytes = "first" },
    }));
    try vfs.mount("", try @import("Memory.zig").create(allocator, &.{
        .{ .path = "a.txt", .bytes = "second" },
    }));

    const bytes = try vfs.read(io, allocator, "a.txt");
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("second", bytes);
}

test "vfs reports assets without a matching mount" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var vfs = Vfs.init(allocator);
    defer vfs.deinit(io);

    try std.testing.expectError(
        error.AssetNotFound,
        vfs.read(io, allocator, "anything"),
    );
}
