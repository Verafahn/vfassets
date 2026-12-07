//! Generic, type-erased asset parser interface.
//!
//! Callers register an `Asset(T)` for every asset type they want to load. The
//! manager copies the `vptr`/`vtable` pair and keeps it for future loads. The
//! object behind `vptr` remains caller-owned and must outlive the manager or
//! the loader that refers to it.
const std = @import("std");

const log = std.log.scoped(.@"vfassets:parser");

/// Builds the parser interface for asset type `T`.
///
/// # Arguments
/// - `T`: concrete value produced by the parser.
///
/// # Return
/// A struct pairing an opaque context with a parser vtable.
///
/// # Note
/// The context behind `vptr` remains caller-owned. It must outlive the
/// manager or the loader that refers to it.
pub fn Asset(comptime T: type) type {
    return struct {
        /// Opaque parser context.
        vptr: *anyopaque,
        /// Parser operations.
        vtable: *const VTable,

        /// Operations supplied by an asset parser.
        pub const VTable = struct {
            /// Converts bytes into `T`.
            from: *const fn (*anyopaque, bytes: []const u8) T,
        };

        /// Parses `bytes` through this asset's vtable.
        ///
        /// # Arguments
        /// - `bytes`: complete asset contents.
        ///
        /// # Return
        /// The parsed value.
        pub inline fn from(self: @This(), bytes: []const u8) T {
            log.debug("parsing asset as {s} ({d} bytes)", .{ @typeName(T), bytes.len });
            return self.vtable.from(self.vptr, bytes);
        }
    };
}

test "asset forwards bytes to the registered parser" {
    const Context = struct {
        value: u32 = 0,

        fn parse(ctx: *anyopaque, bytes: []const u8) u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.value = @intCast(bytes.len);
            return self.value;
        }
    };

    var context: Context = .{};
    const asset = Asset(u32){
        .vptr = &context,
        .vtable = &.{ .from = Context.parse },
    };

    try std.testing.expectEqual(@as(u32, 3), asset.from("abc"));
    try std.testing.expectEqual(@as(u32, 3), context.value);
}
