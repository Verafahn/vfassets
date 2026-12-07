//! Fallback policies used when an asset cannot be read or parsed.
const std = @import("std");
const Allocator = std.mem.Allocator;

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
/// `value` points at a caller-owned fallback instance shared by every failed
/// load. `factory` produces a fresh fallback value per failed load; the manager
/// owns the returned value.
pub fn Fallback(comptime T: type) type {
    return union(enum) {
        none,
        value: *const T,
        factory: Factory,

        pub const Factory = *const fn (
            allocator: Allocator,
            resource: []const u8,
            failure: Failure,
        ) Allocator.Error!T;
    };
}
