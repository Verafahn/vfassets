//! Type-erased byte stream source.
//!
//! This is the lowest layer of the asset pipeline. Implementations are only
//! responsible for turning a logical path into an owned byte buffer. They do
//! not know anything about asset types, parsing, or resource lifetimes.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Source = @This();

ctx: *anyopaque,
vtable: *const VTable,

pub const VTable = struct {
    read: *const fn (ctx: *anyopaque, io: Io, allocator: Allocator, path: []const u8) ReadError![]u8,
    deinit: *const fn (ctx: *anyopaque, io: Io, allocator: Allocator) void,
};

pub const ReadError = error{
    AssetNotFound,
    AccessDenied,
    ArchiveCorrupt,
    UnsupportedFormat,
} || Allocator.Error || Io.Cancelable || Io.UnexpectedError;

/// Reads the whole path into an owned buffer allocated with `allocator`.
pub inline fn read(self: Source, io: Io, allocator: Allocator, path: []const u8) ReadError![]u8 {
    return self.vtable.read(self.ctx, io, allocator, path);
}

/// Releases the context owned by this source.
pub inline fn deinit(self: Source, io: Io, allocator: Allocator) void {
    self.vtable.deinit(self.ctx, io, allocator);
}

/// Removes leading path separators. Archive and in-memory backends normalize
/// separators when they build their lookup keys.
pub fn normalizePath(path: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, path, "/\\");
    if (std.mem.findScalar(u8, trimmed, '\\') == null) return trimmed;
    return trimmed;
}

/// Returns whether `path`, after normalization, stays inside its root.
pub fn isSafePath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '\\') return false;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, ".."))
            return false;
    }
    return true;
}

test normalizePath {
    try std.testing.expectEqualStrings("a/b", normalizePath("/\\a/b"));
    try std.testing.expectEqualStrings("a/b", normalizePath("a/b"));
}

test isSafePath {
    try std.testing.expect(isSafePath("a/b.txt"));
    try std.testing.expect(!isSafePath("../a.txt"));
    try std.testing.expect(!isSafePath("a/../../b"));
    try std.testing.expect(!isSafePath("/absolute"));
}
