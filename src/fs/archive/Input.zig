//! Shared input entry type for archive writers.

/// One file to write into an archive.
pub const Entry = struct {
    /// Archive-relative path using forward slashes.
    path: []const u8,
    /// File contents to encode.
    data: []const u8,
};
