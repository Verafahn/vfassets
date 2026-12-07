//! Type-erased byte stream source.
//!
//! This is the lowest layer of the asset pipeline. Implementations are only
//! responsible for turning a logical path into an owned byte buffer. They do
//! not know anything about asset types, parsing, or resource lifetimes.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Source = @This();

/// Opaque implementation state passed to every vtable function.
ctx: *anyopaque,
/// Operation table for this source.
vtable: *const VTable,

/// Operations implemented by a concrete byte source.
pub const VTable = struct {
    /// Reads `path` into an owned buffer allocated with `allocator`.
    read: *const fn (ctx: *anyopaque, io: Io, allocator: Allocator, path: []const u8) ReadError![]u8,
    /// Releases `ctx` using the allocator that created the source.
    deinit: *const fn (ctx: *anyopaque, io: Io, allocator: Allocator) void,
};

/// Errors a byte source may report.
pub const ReadError = error{
    AssetNotFound,
    AccessDenied,
    ArchiveCorrupt,
    UnsupportedFormat,
} || Allocator.Error || Io.Cancelable || Io.UnexpectedError;

/// Reads the whole path into an owned buffer allocated with `allocator`.
///
/// # Arguments
/// - `io`: I/O implementation used by the source.
/// - `allocator`: allocator for the returned buffer.
/// - `path`: source-relative path.
///
/// # Return
/// An owned buffer that the caller must free with `allocator`.
///
/// # Note
/// The returned buffer is owned by the caller even though the source remains
/// responsible for its own internal memory.
pub inline fn read(self: Source, io: Io, allocator: Allocator, path: []const u8) ReadError![]u8 {
    return self.vtable.read(self.ctx, io, allocator, path);
}

/// Releases the context owned by this source.
///
/// # Arguments
/// - `io`: I/O implementation used by the source.
/// - `allocator`: allocator that created the source.
///
/// # Note
/// Sources are consumed by VFS mounting; this is normally called by
/// `Vfs.deinit`.
pub inline fn deinit(self: Source, io: Io, allocator: Allocator) void {
    self.vtable.deinit(self.ctx, io, allocator);
}

/// Removes leading path separators.
///
/// # Arguments
/// - `path`: path to normalize.
///
/// # Return
/// The path slice without leading `/` or `\` characters.
pub fn normalizePath(path: []const u8) []const u8 {
    return std.mem.trimStart(u8, path, "/\\");
}

/// Returns whether `path` stays inside its root.
///
/// # Arguments
/// - `path`: path to validate.
///
/// # Return
/// `true` when the path is non-empty, relative, and contains no `.` or `..`
/// component.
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
