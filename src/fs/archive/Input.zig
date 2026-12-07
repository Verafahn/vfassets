//! Shared input entry type for archive writers.
pub const Entry = struct {
    /// Archive-relative path using forward slashes.
    path: []const u8,
    data: []const u8,
};
