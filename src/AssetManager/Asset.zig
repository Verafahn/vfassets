//! Generic, type-erased asset parser interface.
//!
//! Callers register an `Asset(T)` for every asset type they want to load. The
//! manager owns the parse context only for the duration of the registration;
//! the supplied `vptr` must therefore remain valid for the manager lifetime
//! unless the caller can guarantee it outlives the manager.
const std = @import("std");

const log = std.log.scoped(.@"vfassets:parser");

pub fn Asset(comptime T: type) type {
    return struct {
        vptr: *anyopaque,
        vtable: *const VTable,

        pub const VTable = struct {
            from: *const fn (*anyopaque, bytes: []const u8) T,
        };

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
