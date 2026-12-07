//! Fallback policies used when an asset cannot be read or parsed.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Reason a load handed control to a fallback policy.
pub const Failure = enum {
    /// The registry/source did not contain the requested resource.
    not_found,
    /// The source failed while opening or reading the resource.
    read_failed,
    /// The registered parser rejected the bytes.
    parse_failed,
};

/// Configures what a manager should return when loading fails.
///
/// # Arguments
/// - `T`: asset type protected by the fallback.
///
/// # Return
/// A union accepting no fallback, a shared value, or a factory.
///
/// # Note
/// `value` points at caller-owned memory shared by every failed load.
/// `factory` produces a manager-owned value per failed load.
pub fn Fallback(comptime T: type) type {
    return union(enum) {
        none,
        /// Shared fallback instance; the manager does not destroy it.
        value: *const T,
        /// Produces a fresh fallback value for each failed load.
        factory: Factory,

        /// Signature of a fallback factory.
        pub const Factory = *const fn (
            allocator: Allocator,
            resource: []const u8,
            failure: Failure,
        ) Allocator.Error!T;
    };
}
